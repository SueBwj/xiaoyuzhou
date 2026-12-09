import Foundation
import XiaoyuzhouExporterCore

/// Shared authenticated `xyz-axi` account client.
/// - Reuses credentials from `KeychainSessionCoordinator` with cross-process generation & refresh claim locking.
/// - Performs at most one token refresh on explicit 401 per invocation.
/// - Latches terminal authentication errors (`notLoggedIn`, `credentialUnreadable`, `authExpired`,
///   `refreshFailed`, `forbidden`, `captchaOrChallenge`) so subsequent outbound requests in the
///   same client lifecycle short-circuit immediately without touching the network.
public actor XYZAXIAccountClient {
    public struct ProfileProbeResult: Sendable, Equatable {
        public let uid: String
        public let refreshed: Bool
    }

    private let transport: XYZAXITransport
    private let coordinator: KeychainSessionCoordinator
    private let clock: @Sendable () -> Date

    private var terminalAuthError: ExporterError?
    private var cachedSession: KeychainSessionCoordinator.Snapshot?
    private var refreshedFromGeneration: UInt64?
    private var inFlightRefresh: (generation: UInt64, task: Task<StoredCredentials, Error>)?

    public init(
        transport: XYZAXITransport = XYZAXIURLSessionTransport(),
        coordinator: KeychainSessionCoordinator,
        initialSession: KeychainSessionCoordinator.Snapshot? = nil,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.transport = transport
        self.coordinator = coordinator
        self.cachedSession = initialSession
        self.clock = clock
    }

    public var latchedTerminalError: ExporterError? {
        terminalAuthError
    }

    public func probeProfile() async throws -> ProfileProbeResult {
        let (json, refreshed) = try await performAuthenticatedRequest(operation: .profileGet)
        let obj = json.objectValue
        let uid = Self.nonEmpty(
            obj?["data"]?.objectValue?["uid"]?.stringValue
                ?? obj?["data"]?.objectValue?["user"]?.objectValue?["uid"]?.stringValue
                ?? obj?["uid"]?.stringValue
        )
        guard let uid else {
            throw ExporterError.invalidResponseShape(operation: XYZAXIOperation.profileGet.rawValue)
        }
        return ProfileProbeResult(uid: uid, refreshed: refreshed)
    }

    public func performAuthenticatedRequest(
        operation: XYZAXIOperation,
        queryItems: [URLQueryItem] = [],
        payload: [String: JSONValue]? = nil
    ) async throws -> (json: JSONValue, refreshed: Bool) {
        if let terminalAuthError {
            throw terminalAuthError
        }
        guard operation.isAppAuthenticatedOperation else {
            throw ExporterError.disallowedRequest(
                operation: operation.rawValue,
                reason: "non_authenticated_operation"
            )
        }

        let session = try resolveActiveSession()
        let currentCredentials = session.credentials!
        cachedSession = session

        let bodyData: Data?
        if let payload {
            let foundationObject = Self.jsonObject(from: .object(payload))
            guard JSONSerialization.isValidJSONObject(foundationObject) else {
                throw ExporterError.invalidArguments("Request payload contains invalid JSON values")
            }
            bodyData = try JSONSerialization.data(withJSONObject: foundationObject, options: [])
        } else {
            bodyData = nil
        }

        let firstResponse = try await transport.send(
            operation: operation,
            queryItems: queryItems,
            headers: Self.appHeaders(
                credentials: currentCredentials,
                operation: operation,
                clock: clock
            ),
            body: bodyData
        )
        if let terminalAuthError {
            throw terminalAuthError
        }

        if let blocked = Self.detectForbiddenOrChallenge(firstResponse, operation: operation) {
            return try failWithTerminal(blocked)
        }

        if Self.isExplicitAuthExpired(firstResponse) {
            let refreshedCredentials = try await refreshCredentials(
                current: currentCredentials,
                generation: session.generation,
                triggeringOperation: operation
            )
            let retryResponse = try await transport.send(
                operation: operation,
                queryItems: queryItems,
                headers: Self.appHeaders(
                    credentials: refreshedCredentials,
                    operation: operation,
                    clock: clock
                ),
                body: bodyData
            )
            if let terminalAuthError {
                throw terminalAuthError
            }
            if let blocked = Self.detectForbiddenOrChallenge(retryResponse, operation: operation) {
                return try failWithTerminal(blocked)
            }
            if Self.isExplicitAuthExpired(retryResponse) {
                return try failWithTerminal(.authExpired(operation: operation.rawValue))
            }
            let parsed = try parseAuthenticatedResponse(retryResponse, operation: operation)
            return (parsed, true)
        }

        let parsed = try parseAuthenticatedResponse(firstResponse, operation: operation)
        return (parsed, false)
    }

    private func resolveActiveSession() throws -> KeychainSessionCoordinator.Snapshot {
        if let cached = cachedSession, cached.credentials != nil {
            return cached
        }
        let session: KeychainSessionCoordinator.Snapshot
        do {
            session = try coordinator.sessionSnapshot()
        } catch let err as ExporterError {
            return try failWithTerminal(err)
        } catch {
            return try failWithTerminal(.credentialUnreadable(reason: "snapshot_failed", status: nil))
        }
        guard session.credentials != nil else {
            return try failWithTerminal(.notLoggedIn)
        }
        return session
    }

    private func refreshCredentials(
        current: StoredCredentials,
        generation: UInt64,
        triggeringOperation: XYZAXIOperation
    ) async throws -> StoredCredentials {
        if let terminalAuthError {
            throw terminalAuthError
        }
        if let refreshedFromGeneration {
            if generation == refreshedFromGeneration,
               let cached = cachedSession,
               cached.generation > generation,
               let fresh = cached.credentials
            {
                return fresh
            }
            return try latchAndThrow(.authExpired(operation: triggeringOperation.rawValue))
        }
        if let cached = cachedSession, cached.generation > generation, let fresh = cached.credentials {
            refreshedFromGeneration = generation
            return fresh
        }

        let isLeader: Bool
        let task: Task<StoredCredentials, Error>
        if let inFlight = inFlightRefresh, inFlight.generation == generation {
            isLeader = false
            task = inFlight.task
        } else {
            isLeader = true
            let transport = self.transport
            let coordinator = self.coordinator
            let clock = self.clock
            let created = Task<StoredCredentials, Error> {
                try await Self.executeRefresh(
                    current: current,
                    generation: generation,
                    triggeringOperation: triggeringOperation,
                    transport: transport,
                    coordinator: coordinator,
                    clock: clock
                )
            }
            inFlightRefresh = (generation: generation, task: created)
            task = created
        }
        defer {
            if isLeader, inFlightRefresh?.generation == generation {
                inFlightRefresh = nil
            }
        }
        do {
            let updated = try await task.value
            if refreshedFromGeneration == nil {
                refreshedFromGeneration = generation
            }
            if (cachedSession?.generation ?? 0) <= generation {
                cachedSession = KeychainSessionCoordinator.Snapshot(generation: generation + 1, credentials: updated)
            }
            return updated
        } catch let err as ExporterError {
            return try latchAndThrow(err)
        } catch {
            return try latchAndThrow(.refreshFailed(operation: triggeringOperation.rawValue, status: nil))
        }
    }

    private static func executeRefresh(
        current: StoredCredentials,
        generation: UInt64,
        triggeringOperation: XYZAXIOperation,
        transport: XYZAXITransport,
        coordinator: KeychainSessionCoordinator,
        clock: @Sendable () -> Date
    ) async throws -> StoredCredentials {
        let claim: String
        do {
            guard let acquired = try coordinator.claim(current, generation: generation) else {
                throw ExporterError.refreshFailed(operation: triggeringOperation.rawValue, status: nil)
            }
            claim = acquired
        } catch let err as ExporterError {
            throw err
        } catch {
            throw ExporterError.refreshFailed(operation: triggeringOperation.rawValue, status: nil)
        }

        let headers = Self.refreshHeaders(deviceId: current.deviceId, refreshToken: current.refreshToken, clock: clock)
        let response: HTTPResponseData
        do {
            response = try await transport.send(operation: .refreshToken, queryItems: [], headers: headers, body: nil)
        } catch let err as ExporterError {
            throw err
        } catch {
            throw ExporterError.refreshFailed(operation: triggeringOperation.rawValue, status: nil)
        }

        if let blocked = Self.detectForbiddenOrChallenge(response, operation: .refreshToken) {
            throw blocked
        }
        if response.statusCode == 401 {
            throw ExporterError.refreshFailed(operation: triggeringOperation.rawValue, status: 401)
        }
        guard (200...299).contains(response.statusCode) else {
            throw ExporterError.refreshFailed(operation: triggeringOperation.rawValue, status: response.statusCode)
        }

        let obj = (try? JSONValue.parse(data: response.body))?.objectValue
        if let success = obj?["success"]?.boolValue, !success {
            throw ExporterError.refreshFailed(operation: triggeringOperation.rawValue, status: response.statusCode)
        }
        if let serviceCode = Self.extractServiceCode(obj), serviceCode != 0 && serviceCode != 200 {
            throw ExporterError.refreshFailed(operation: triggeringOperation.rawValue, status: serviceCode)
        }

        let accessCandidates = Self.collectTokenCandidates(
            headerName: "x-jike-access-token",
            response: response,
            object: obj
        )
        let refreshCandidates = Self.collectTokenCandidates(
            headerName: "x-jike-refresh-token",
            response: response,
            object: obj
        )
        guard let tokens = SessionTokens(access: accessCandidates, refresh: refreshCandidates) else {
            throw ExporterError.refreshFailed(operation: triggeringOperation.rawValue, status: nil)
        }

        let updated = tokens.credentials(deviceID: current.deviceId, clock: clock)
        do {
            try coordinator.commit(updated, replacing: current, generation: generation, claim: claim)
        } catch let err as ExporterError {
            throw err
        } catch {
            throw ExporterError.credentialSaveFailed(status: -1)
        }
        return updated
    }

    private func parseAuthenticatedResponse(
        _ response: HTTPResponseData,
        operation: XYZAXIOperation
    ) throws -> JSONValue {
        if let blocked = Self.detectForbiddenOrChallenge(response, operation: operation) {
            return try failWithTerminal(blocked)
        }
        guard (200...299).contains(response.statusCode) else {
            throw ExporterError.httpFailure(operation: operation.rawValue, status: response.statusCode)
        }
        let parsed: JSONValue
        do {
            parsed = try JSONValue.parse(data: response.body)
        } catch {
            throw ExporterError.invalidResponseShape(operation: operation.rawValue)
        }
        guard let obj = parsed.objectValue else {
            throw ExporterError.invalidResponseShape(operation: operation.rawValue)
        }
        if let serviceCode = Self.extractServiceCode(obj), serviceCode != 0 && serviceCode != 200 {
            throw ExporterError.serviceFailure(operation: operation.rawValue, serviceCode: serviceCode)
        }
        if let success = obj["success"]?.boolValue, !success {
            throw ExporterError.serviceFailure(operation: operation.rawValue, serviceCode: response.statusCode)
        }
        return parsed
    }

    private func latchAndThrow<T>(_ error: ExporterError) throws -> T {
        terminalAuthError = error
        throw error
    }

    private func failWithTerminal<T>(_ error: ExporterError) throws -> T {
        if Self.isTerminalAuthError(error) {
            terminalAuthError = error
        }
        throw error
    }

    static func isTerminalAuthError(_ error: ExporterError) -> Bool {
        switch error {
        case .notLoggedIn,
             .credentialUnreadable,
             .authExpired,
             .refreshFailed,
             .forbidden,
             .captchaOrChallenge,
             .smsSliderRequired:
            return true
        default:
            return false
        }
    }

    static func appHeaders(
        credentials: StoredCredentials,
        operation: XYZAXIOperation? = nil,
        clock: () -> Date
    ) -> [String: String] {
        var headers = [
            "Host": "api.xiaoyuzhoufm.com",
            "User-Agent": "Xiaoyuzhou/2.98.0 (build:2908; iOS 26.2.1)",
            "Market": "AppStore",
            "App-BuildNo": "2908",
            "OS": "ios",
            "Manufacturer": "Apple",
            "BundleID": "app.podcast.cosmos",
            "Connection": "keep-alive",
            "abtest-info": "{\"old_user_discovery_feed\":\"enable\"}",
            "Accept-Language": "zh-Hans-CN;q=1.0, zh-Hant-HK;q=0.9",
            "Model": "iPhone18,1",
            "app-permissions": "100000",
            "Accept": "*/*",
            "Content-Type": "application/json",
            "App-Version": "2.98.0",
            "WifiConnected": "true",
            "OS-Version": "26.2.1",
            "x-custom-xiaoyuzhou-app-dev": "",
            "x-jike-device-id": credentials.deviceId,
            "x-jike-device-properties": "",
            "x-jike-access-token": credentials.accessToken,
            "Local-Time": isoTimestamp(clock()),
            "Timezone": "Asia/Shanghai",
        ]
        if operation == .playlistPatch {
            headers["x-jike-device-name"] = "xyz-axi"
        }
        return headers
    }

    static func refreshHeaders(
        deviceId: String,
        refreshToken: String,
        clock: () -> Date
    ) -> [String: String] {
        [
            "Host": "api.xiaoyuzhoufm.com",
            "User-Agent": "Xiaoyuzhou/2.98.0 (build:2908; iOS 26.2.1)",
            "Market": "AppStore",
            "App-BuildNo": "2908",
            "OS": "ios",
            "Manufacturer": "Apple",
            "BundleID": "app.podcast.cosmos",
            "Connection": "keep-alive",
            "Accept": "*/*",
            "Content-Type": "application/x-www-form-urlencoded; charset=utf-8",
            "App-Version": "2.98.0",
            "OS-Version": "26.2.1",
            "x-jike-device-id": deviceId,
            "x-jike-device-properties": "",
            "x-jike-refresh-token": refreshToken,
            "Local-Time": isoTimestamp(clock()),
            "Timezone": "Asia/Shanghai",
        ]
    }

    static func isExplicitAuthExpired(_ response: HTTPResponseData) -> Bool {
        if response.statusCode == 401 {
            return true
        }
        if let obj = (try? JSONValue.parse(data: response.body))?.objectValue,
           extractServiceCode(obj) == 401 {
            return true
        }
        return false
    }

    static func detectForbiddenOrChallenge(
        _ response: HTTPResponseData,
        operation: XYZAXIOperation
    ) -> ExporterError? {
        let obj = (try? JSONValue.parse(data: response.body))?.objectValue
        let serviceCode = extractServiceCode(obj)
        if serviceCode == 1003 {
            return .captchaOrChallenge(operation: operation.rawValue, status: response.statusCode)
        }
        let errorTag = (
            obj?["error"]?.stringValue
                ?? obj?["type"]?.stringValue
                ?? obj?["reason"]?.stringValue
                ?? ""
        ).lowercased()
        let msg = (
            obj?["message"]?.stringValue
                ?? obj?["msg"]?.stringValue
                ?? obj?["toast"]?.stringValue
                ?? ""
        ).lowercased()
        let combined = "\(errorTag) \(msg)"

        if combined.contains("captcha")
            || combined.contains("challenge")
            || combined.contains("geetest")
            || combined.contains("slider")
            || combined.contains("滑动")
            || combined.contains("人机")
        {
            return .captchaOrChallenge(operation: operation.rawValue, status: response.statusCode)
        }
        if response.statusCode == 403 || serviceCode == 403 {
            return .forbidden(operation: operation.rawValue, status: 403)
        }
        return nil
    }

    static func extractServiceCode(_ obj: [String: JSONValue]?) -> Int? {
        obj?["code"]?.intValue
    }

    static func collectTokenCandidates(
        headerName: String,
        response: HTTPResponseData,
        object: [String: JSONValue]?
    ) -> [String] {
        var values: [String] = []
        for (key, value) in response.headers where key.lowercased() == headerName {
            if let nonEmpty = nonEmpty(value) {
                values.append(nonEmpty)
            }
        }
        if let rootVal = nonEmpty(object?[headerName]?.stringValue) {
            values.append(rootVal)
        }
        if let dataVal = nonEmpty(object?["data"]?.objectValue?[headerName]?.stringValue) {
            values.append(dataVal)
        }
        return values
    }

    private static func jsonObject(from value: JSONValue) -> Any {
        switch value {
        case .object(let dict): return dict.mapValues(jsonObject(from:))
        case .array(let arr): return arr.map(jsonObject(from:))
        case .string(let s): return s
        case .integer(let i): return i
        case .number(let d): return d
        case .bool(let b): return b
        case .null: return NSNull()
        }
    }

    static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}
