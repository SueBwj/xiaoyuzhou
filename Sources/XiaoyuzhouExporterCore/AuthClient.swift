import Foundation

/// Explicit authentication and read-only API client for Xiaoyuzhou.
/// - SMS login (`sendSMSCode` / `loginWithSMS`) is only invoked by the explicit `login` command.
/// - Export operations reuse Keychain credentials, perform at most one token refresh per
///   explicitly expired request, atomically save refreshed credentials before retrying once,
///   and stop immediately on 403, captcha/challenge, refresh failure, or unreadable credentials.
public protocol RefreshClaimStore: Sendable {
    // A successful claim must be durable before it is returned; an uncertain claim stays unavailable.
    func claim(_ credentials: StoredCredentials, generation: UInt64) throws -> String?
    // The replacement must be atomic with checking the claim and the original generation.
    func commit(_ credentials: StoredCredentials, replacing original: StoredCredentials, generation: UInt64, claim: String) throws
}

public final class XiaoyuzhouClient: Sendable {
    private let transport: HTTPTransport
    private let credentialStore: CredentialStore
    private let refreshClaimStore: (any RefreshClaimStore)?
    private let refreshGeneration: UInt64?
    private let deviceIdGenerator: @Sendable () -> String
    private let clock: @Sendable () -> Date

    public init(
        transport: HTTPTransport = URLSessionTransport(),
        credentialStore: CredentialStore = KeychainCredentialStore(),
        deviceIdGenerator: @escaping @Sendable () -> String = { UUID().uuidString },
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.transport = transport
        self.credentialStore = credentialStore
        self.refreshClaimStore = nil
        self.refreshGeneration = nil
        self.deviceIdGenerator = deviceIdGenerator
        self.clock = clock
    }

    // The generation must come from the same atomic snapshot as the credentials used for the read.
    @_spi(OfflineSessionTesting)
    public init(
        transport: HTTPTransport,
        credentialStore: CredentialStore,
        refreshClaimStore: any RefreshClaimStore,
        refreshGeneration: UInt64,
        deviceIdGenerator: @escaping @Sendable () -> String = { UUID().uuidString },
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.transport = transport
        self.credentialStore = credentialStore
        self.refreshClaimStore = refreshClaimStore
        self.refreshGeneration = refreshGeneration
        self.deviceIdGenerator = deviceIdGenerator
        self.clock = clock
    }

    // MARK: - Explicit Interactive Login (only triggered by `login`)

    public func sendSMSCode(phone: String, areaCode: String = "+86") async throws {
        let trimmedPhone = phone.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedArea = areaCode.trimmingCharacters(in: .whitespacesAndNewlines)
        try SMSInput.validate(phone: trimmedPhone, areaCode: trimmedArea)
        try Task.checkCancellation()
        _ = try credentialStore.load()
        try Task.checkCancellation()

        let payload: [String: String] = [
            "mobilePhoneNumber": trimmedPhone,
            "areaCode": trimmedArea,
        ]
        let body = try JSONEncoder().encode(payload)
        let response = try await transport.send(
            operation: .sendCode,
            headers: appHeaders(),
            body: body
        )
        try Task.checkCancellation()
        try validateAuthResponse(response, operation: .sendCode)
    }

    public func loginWithSMS(
        phone: String,
        verifyCode: String,
        areaCode: String = "+86"
    ) async throws {
        let trimmedPhone = phone.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedCode = verifyCode.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedArea = areaCode.trimmingCharacters(in: .whitespacesAndNewlines)
        try SMSInput.validate(phone: trimmedPhone, areaCode: trimmedArea)
        guard SMSInput.isDigits(trimmedCode) else {
            throw ExporterError.invalidArguments("enter the verification code with digits only")
        }
        try Task.checkCancellation()
        let existing = try credentialStore.load()
        try Task.checkCancellation()

        let payload: [String: String] = [
            "areaCode": trimmedArea,
            "verifyCode": trimmedCode,
            "mobilePhoneNumber": trimmedPhone,
        ]
        let body = try JSONEncoder().encode(payload)
        let response = try await transport.send(
            operation: .loginWithSMS,
            headers: appHeaders(),
            body: body
        )
        try Task.checkCancellation()
        let rootObject = try validateAuthResponse(response, operation: .loginWithSMS)
        let dataObj = rootObject?["data"]?.objectValue
        func values(for name: String) -> [String] {
            var values = response.headers.compactMap { key, value in
                key.lowercased() == name ? value : nil
            }
            if let field = dataObj?[name] { values.append(field.stringValue ?? "") }
            return values
        }
        guard let tokens = SessionTokens(access: values(for: "x-jike-access-token"),
                                         refresh: values(for: "x-jike-refresh-token")) else {
            throw ExporterError.invalidResponseShape(operation: AllowedOperation.loginWithSMS.rawValue)
        }
        let credentials = tokens.credentials(deviceID: existing?.deviceId ?? deviceIdGenerator(), clock: clock)
        try Task.checkCancellation()
        try credentialStore.save(credentials)
    }

    // MARK: - Read-only API Requests with Single-Refresh Recovery

    public func loadCredentials() throws -> StoredCredentials {
        guard let credentials = try credentialStore.load() else {
            throw ExporterError.notLoggedIn
        }
        return credentials
    }

    public func performRead(
        operation: AllowedOperation,
        payload: [String: Any],
        credentials: inout StoredCredentials
    ) async throws -> JSONValue {
        guard operation.isExportReadOperation else {
            throw ExporterError.disallowedRequest(
                operation: operation.rawValue,
                reason: "non_read_operation_in_export"
            )
        }
        let bodyData = try JSONSerialization.data(withJSONObject: payload, options: [])

        let firstResponse = try await transport.send(
            operation: operation,
            headers: appHeaders(credentials: credentials),
            body: bodyData
        )

        // The offline coordination path rejects challenges before expiry without changing legacy exports.
        if refreshClaimStore != nil, let blocked = detectForbiddenOrChallenge(firstResponse, operation: operation) {
            throw blocked
        }
        if isExplicitAuthExpired(firstResponse) {
            let refreshed = try await refreshCredentials(
                current: credentials,
                triggeringOperation: operation
            )
            credentials = refreshed

            let retryResponse = try await transport.send(
                operation: operation,
                headers: appHeaders(credentials: credentials),
                body: bodyData
            )
            if isExplicitAuthExpired(retryResponse) {
                throw ExporterError.authExpired(operation: operation.rawValue)
            }
            return try parseReadResponse(retryResponse, operation: operation)
        }

        return try parseReadResponse(firstResponse, operation: operation)
    }

    private func refreshCredentials(
        current: StoredCredentials,
        triggeringOperation: AllowedOperation
    ) async throws -> StoredCredentials {
        let claim: String?
        if let refreshClaimStore, let refreshGeneration {
            guard let acquired = try refreshClaimStore.claim(current, generation: refreshGeneration) else {
                throw ExporterError.refreshFailed(operation: triggeringOperation.rawValue, status: nil)
            }
            claim = acquired
        } else {
            claim = nil
        }
        var headers = appHeaders(credentials: current, contentType: "application/x-www-form-urlencoded; charset=utf-8")
        headers["x-jike-refresh-token"] = current.refreshToken

        let response: HTTPResponseData
        do {
            response = try await transport.send(
                operation: .refreshToken,
                headers: headers,
                body: nil
            )
        } catch let err as ExporterError {
            throw err
        } catch {
            throw ExporterError.refreshFailed(operation: triggeringOperation.rawValue, status: nil)
        }

        if let challengeOrForbidden = detectForbiddenOrChallenge(response, operation: .refreshToken) {
            throw challengeOrForbidden
        }

        guard (200...299).contains(response.statusCode) else {
            throw ExporterError.refreshFailed(
                operation: triggeringOperation.rawValue,
                status: response.statusCode
            )
        }

        let json = try? JSONValue.parse(data: response.body)
        let obj = json?.objectValue
        if let success = obj?["success"]?.boolValue, !success {
            throw ExporterError.refreshFailed(operation: triggeringOperation.rawValue, status: response.statusCode)
        }
        if let serviceCode = extractServiceCode(obj), serviceCode != 0 && serviceCode != 200 {
            throw ExporterError.refreshFailed(operation: triggeringOperation.rawValue, status: serviceCode)
        }

        let newAccess = nonEmptyToken(
            response.headerValue(forCaseInsensitiveName: "x-jike-access-token")
                ?? obj?["x-jike-access-token"]?.stringValue
                ?? obj?["data"]?.objectValue?["x-jike-access-token"]?.stringValue
        )
        let newRefresh = nonEmptyToken(
            response.headerValue(forCaseInsensitiveName: "x-jike-refresh-token")
                ?? obj?["x-jike-refresh-token"]?.stringValue
                ?? obj?["data"]?.objectValue?["x-jike-refresh-token"]?.stringValue
        )

        guard let newAccess, let newRefresh else {
            throw ExporterError.refreshFailed(operation: triggeringOperation.rawValue, status: nil)
        }

        let updated = StoredCredentials(
            accessToken: newAccess,
            refreshToken: newRefresh,
            deviceId: current.deviceId,
            savedAt: isoTimestamp(clock())
        )
        if let refreshClaimStore, let refreshGeneration, let claim {
            try refreshClaimStore.commit(updated, replacing: current, generation: refreshGeneration, claim: claim)
        } else {
            try credentialStore.save(updated)
        }
        return updated
    }

    // MARK: - Response Classification

    @discardableResult
    private func validateAuthResponse(
        _ response: HTTPResponseData,
        operation: AllowedOperation
    ) throws -> [String: JSONValue]? {
        let status = response.statusCode
        let obj = (try? JSONValue.parse(data: response.body))?.objectValue
        let serviceErrorCode = extractServiceCode(obj).flatMap { $0 == 0 || $0 == 200 ? nil : $0 }
        let failure: ExporterError
        if let classified = classifyForbiddenOrChallenge(status: status, object: obj, operation: operation) {
            failure = classified
        } else if status == 401 || serviceErrorCode == 401 {
            failure = .httpFailure(operation: operation.rawValue, status: 401)
        } else if !(200...299).contains(status) {
            failure = .httpFailure(operation: operation.rawValue, status: status)
        } else if let serviceErrorCode {
            failure = .serviceFailure(operation: operation.rawValue, serviceCode: serviceErrorCode)
        } else if obj?["success"]?.boolValue == false {
            failure = .httpFailure(operation: operation.rawValue, status: status)
        } else {
            return obj
        }

        if operation == .loginWithSMS, let serviceErrorCode {
            let reason: ExporterError.SMSVerificationFailureReason = switch failure {
            case .forbidden: .forbidden
            case .captchaOrChallenge: .challenge
            case .serviceFailure: .serviceFailure
            default: .httpFailure
            }
            throw ExporterError.smsVerificationFailure(reason: reason, status: status, serviceCode: serviceErrorCode)
        }
        throw failure
    }

    private func parseReadResponse(
        _ response: HTTPResponseData,
        operation: AllowedOperation
    ) throws -> JSONValue {
        if let err = detectForbiddenOrChallenge(response, operation: operation) {
            throw err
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
        if let serviceCode = extractServiceCode(obj) {
            if serviceCode == 403 {
                throw ExporterError.forbidden(operation: operation.rawValue, status: 403)
            }
            if serviceCode != 0 && serviceCode != 200 {
                throw ExporterError.serviceFailure(operation: operation.rawValue, serviceCode: serviceCode)
            }
        }
        if let success = obj["success"]?.boolValue, !success {
            throw ExporterError.serviceFailure(operation: operation.rawValue, serviceCode: response.statusCode)
        }
        return parsed
    }

    private func isExplicitAuthExpired(_ response: HTTPResponseData) -> Bool {
        if response.statusCode == 401 {
            return true
        }
        if let obj = (try? JSONValue.parse(data: response.body))?.objectValue,
           extractServiceCode(obj) == 401 {
            return true
        }
        return false
    }

    private func detectForbiddenOrChallenge(
        _ response: HTTPResponseData,
        operation: AllowedOperation
    ) -> ExporterError? {
        let obj = (try? JSONValue.parse(data: response.body))?.objectValue
        return classifyForbiddenOrChallenge(status: response.statusCode, object: obj, operation: operation)
    }

    private func classifyForbiddenOrChallenge(
        status: Int,
        object obj: [String: JSONValue]?,
        operation: AllowedOperation
    ) -> ExporterError? {
        let serviceCode = extractServiceCode(obj)
        if operation == .sendCode, status == 400, serviceCode == 1003 {
            return .smsSliderRequired
        }
        let errorTag = (
            obj?["error"]?.stringValue
                ?? obj?["type"]?.stringValue
                ?? obj?["reason"]?.stringValue
                ?? ""
        ).lowercased()
        let msg = (obj?["message"]?.stringValue ?? obj?["msg"]?.stringValue ?? "").lowercased()
        let combined = "\(errorTag) \(msg)"

        if combined.contains("captcha")
            || combined.contains("challenge")
            || combined.contains("geetest")
            || combined.contains("slider")
            || combined.contains("滑动")
            || combined.contains("人机")
        {
            return .captchaOrChallenge(operation: operation.rawValue, status: status)
        }
        if status == 403 || serviceCode == 403 {
            return .forbidden(operation: operation.rawValue, status: 403)
        }
        return nil
    }

    private func extractServiceCode(_ obj: [String: JSONValue]?) -> Int? {
        guard let codeVal = obj?["code"] else { return nil }
        return codeVal.intValue
    }

    private func nonEmptyToken(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty
        else {
            return nil
        }
        return trimmed
    }

    // MARK: - Fixed Header Builders

    private func appHeaders(
        credentials: StoredCredentials? = nil,
        contentType: String = "application/json"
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
            "Content-Type": contentType,
            "App-Version": "2.98.0",
            "WifiConnected": "true",
            "OS-Version": "26.2.1",
            "x-custom-xiaoyuzhou-app-dev": "",
        ]
        if let credentials {
            headers["x-jike-device-id"] = credentials.deviceId
            headers["x-jike-device-properties"] = ""
            headers["x-jike-access-token"] = credentials.accessToken
            headers["Local-Time"] = isoTimestamp(clock())
            headers["Timezone"] = "Asia/Shanghai"
        }
        return headers
    }
}

enum SMSInput {
    static func isDigits(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.allSatisfy { (48...57).contains($0) }
    }

    static func isAreaCode(_ value: String) -> Bool {
        let digits = String(value.dropFirst())
        return value.hasPrefix("+") && digits.utf8.count <= 3 && digits.first != "0" && isDigits(digits)
    }

    static func isPhoneNumber(_ value: String, areaCode: String) -> Bool {
        // E.164 permits up to 15 digits including the calling code.
        isDigits(value) && value.utf8.count <= 16 - areaCode.utf8.count
    }

    static func validate(phone: String, areaCode: String) throws {
        guard isAreaCode(areaCode), isPhoneNumber(phone, areaCode: areaCode) else {
            throw ExporterError.invalidArguments("enter the phone number as digits and the country calling code separately")
        }
    }
}

public struct SessionTokens: Sendable {
    public let access: String
    public let refresh: String

    public init?(access: [String], refresh: [String]) {
        func unique(_ candidates: [String]) -> String? {
            let values = Set(candidates.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) })
            guard values.count == 1, let value = values.first, !value.isEmpty,
                  !value.contains(","), !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                return nil
            }
            return value
        }
        guard let access = unique(access), let refresh = unique(refresh) else { return nil }
        self.access = access
        self.refresh = refresh
    }

    public func credentials(deviceID: String, clock: () -> Date) -> StoredCredentials {
        StoredCredentials(accessToken: access, refreshToken: refresh, deviceId: deviceID, savedAt: isoTimestamp(clock()))
    }
}

public func isoTimestamp(_ date: Date) -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter.string(from: date)
}
