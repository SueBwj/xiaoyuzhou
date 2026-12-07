import Foundation
@testable import XiaoyuzhouExporterCore

/// Closed allowlist for the isolated offline QR protocol verification harness.
/// Kept strictly in test code so QR login never enters shipped `xyz-export` commands
/// or expands production `AllowedOperation` before legal client scope and real session proof exist.
enum OfflineQRAuthOperation: String, CaseIterable, Sendable {
    case createSession = "qr.create_session"
    case pollSession = "qr.poll_session"
    case fetchListenerIdentity = "qr.fetch_listener_identity"

    var host: String {
        switch self {
        case .createSession, .pollSession:
            return "accounts.xiaoyuzhoufm.com"
        case .fetchListenerIdentity:
            return "api.xiaoyuzhoufm.com"
        }
    }

    var path: String {
        switch self {
        case .createSession:
            return "/api/qr/create"
        case .pollSession:
            return "/api/qr/poll"
        case .fetchListenerIdentity:
            return "/v1/user/me"
        }
    }

    var method: String {
        switch self {
        case .createSession, .pollSession, .fetchListenerIdentity:
            return "POST"
        }
    }

    var url: URL {
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        components.path = path
        return components.url!
    }
}

/// Errors raised by the offline QR verification state machine without leaking token strings.
enum OfflineQRVerificationError: Error, Equatable, Sendable {
    case disallowedEndpoint(String)
    case redirectRejected(status: Int)
    case transportFailure(String)
    case rateLimited(status: Int)
    case expired
    case cancelled
    case pollLimitExceeded
    case staleSessionResponse(expected: String, received: String)
    case invalidResponseShape
    case incompleteCredentials
    case identityMismatch(webUid: String?, listenerUid: String?)
    case credentialSaveFailed
}

struct OfflineQRSessionTicket: Equatable, Sendable {
    let sessionId: String
    let qrPayloadURL: URL
    let expiresAt: Date
}

enum OfflineQRPollState: String, Sendable {
    case waiting
    case scanned
    case confirmed
    case cancelled
    case expired
}

struct OfflineQRVerificationOutcome: Equatable, Sendable {
    let sessionId: String
    let verifiedUid: String
    let pollCount: Int
    let storedCredentials: StoredCredentials
}

/// Strict policy gate separating QR web auth endpoints from exporter read endpoints
/// and rejecting arbitrary domains, write routes, non-HTTPS schemes, and redirects.
enum OfflineQRNetworkPolicy {
    static func validate(request: URLRequest, operation: OfflineQRAuthOperation) throws {
        guard let url = request.url,
              url.scheme?.lowercased() == "https",
              url.user == nil,
              url.password == nil,
              url.port == nil,
              url.query == nil,
              url.fragment == nil,
              url.host?.lowercased() == operation.host,
              url.path == operation.path,
              (request.httpMethod ?? "").uppercased() == operation.method
        else {
            throw OfflineQRVerificationError.disallowedEndpoint(request.url?.absoluteString ?? "missing_url")
        }
    }

    static func resolveAuthOperation(url: URL, method: String) throws -> OfflineQRAuthOperation {
        guard url.scheme?.lowercased() == "https",
              url.user == nil,
              url.password == nil,
              url.port == nil,
              url.query == nil,
              url.fragment == nil
        else {
            throw OfflineQRVerificationError.disallowedEndpoint(url.absoluteString)
        }
        let host = url.host?.lowercased() ?? ""
        let path = url.path
        let upperMethod = method.uppercased()
        for op in OfflineQRAuthOperation.allCases where op.host == host && op.path == path && op.method == upperMethod {
            return op
        }
        throw OfflineQRVerificationError.disallowedEndpoint("\(upperMethod) \(url.absoluteString)")
    }
}

private final class OfflineRedirectBlocker: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var blockedTaskIDs: Set<Int> = []

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        lock.lock()
        blockedTaskIDs.insert(task.taskIdentifier)
        lock.unlock()
        completionHandler(nil)
    }

    func consumeRedirectBlocked(taskIdentifier: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return blockedTaskIDs.remove(taskIdentifier) != nil
    }
}

/// Dedicated ephemeral URLProtocol isolated from `MockURLProtocol` in `XiaoyuzhouExporterTests`
/// so both suites can execute deterministically without sharing static state.
final class OfflineMockURLProtocol: URLProtocol, @unchecked Sendable {
    private final class State: @unchecked Sendable {
        private let lock = NSLock()
        private var handler: (@Sendable (RecordedRequest) -> MockProtocolResult)?
        private var requests: [RecordedRequest] = []

        func reset(handler: @escaping @Sendable (RecordedRequest) -> MockProtocolResult) {
            lock.lock()
            self.handler = handler
            self.requests = []
            lock.unlock()
        }

        func recordAndHandle(_ request: RecordedRequest) -> (@Sendable (RecordedRequest) -> MockProtocolResult)? {
            lock.lock()
            requests.append(request)
            let current = handler
            lock.unlock()
            return current
        }

        func snapshot() -> [RecordedRequest] {
            lock.lock()
            defer { lock.unlock() }
            return requests
        }
    }

    private static let state = State()

    static func reset(handler: @escaping @Sendable (RecordedRequest) -> MockProtocolResult) {
        state.reset(handler: handler)
    }

    static func recordedRequests() -> [RecordedRequest] {
        state.snapshot()
    }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let recorded = RecordedRequest(
            url: request.url!,
            method: request.httpMethod ?? "GET",
            headers: request.allHTTPHeaderFields ?? [:],
            bodyData: readBody(request)
        )
        guard let handler = Self.state.recordAndHandle(recorded) else {
            client?.urlProtocol(self, didFailWithError: NSError(domain: "OfflineMockURLProtocol", code: -1))
            return
        }

        switch handler(recorded) {
        case .response(let status, let headers, let body):
            let http = HTTPURLResponse(
                url: recorded.url,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: headers
            )!
            client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)

        case .redirect(let status, let location):
            let http = HTTPURLResponse(
                url: recorded.url,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: ["Location": location]
            )!
            let nextRequest = URLRequest(url: URL(string: location)!)
            client?.urlProtocol(self, wasRedirectedTo: nextRequest, redirectResponse: http)
            client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)

        case .error(let err):
            client?.urlProtocol(self, didFailWithError: err)
        }
    }

    override func stopLoading() {}

    private func readBody(_ request: URLRequest) -> Data? {
        if let body = request.httpBody {
            return body
        }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

/// Ephemeral URLSession transport for offline QR auth verification, mirroring the main exporter's
/// no-proxy, no-cookie, no-cache, and no-redirect hardening.
final class OfflineQRTransport: @unchecked Sendable {
    let configuration: URLSessionConfiguration
    private let session: URLSession
    private let redirectBlocker: OfflineRedirectBlocker

    init(protocolClasses: [AnyClass] = [OfflineMockURLProtocol.self]) {
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.protocolClasses = protocolClasses
        let blocker = OfflineRedirectBlocker()
        self.configuration = config
        self.redirectBlocker = blocker
        self.session = URLSession(configuration: config, delegate: blocker, delegateQueue: nil)
    }

    deinit {
        session.invalidateAndCancel()
    }

    func send(
        operation: OfflineQRAuthOperation,
        headers: [String: String],
        body: Data?
    ) async throws -> HTTPResponseData {
        var request = URLRequest(url: operation.url)
        request.httpMethod = operation.method
        request.httpShouldHandleCookies = false
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        request.httpBody = body

        try OfflineQRNetworkPolicy.validate(request: request, operation: operation)

        final class TaskIDBox: @unchecked Sendable {
            private let lock = NSLock()
            private var id = -1
            func set(_ value: Int) {
                lock.lock()
                id = value
                lock.unlock()
            }
            func get() -> Int {
                lock.lock()
                defer { lock.unlock() }
                return id
            }
        }
        let taskIDBox = TaskIDBox()

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await withCheckedThrowingContinuation { continuation in
                let task = session.dataTask(with: request) { data, response, error in
                    if let error {
                        continuation.resume(throwing: error)
                        return
                    }
                    guard let data, let response else {
                        continuation.resume(throwing: OfflineQRVerificationError.invalidResponseShape)
                        return
                    }
                    continuation.resume(returning: (data, response))
                }
                taskIDBox.set(task.taskIdentifier)
                task.resume()
            }
        } catch let err as OfflineQRVerificationError {
            throw err
        } catch {
            if redirectBlocker.consumeRedirectBlocked(taskIdentifier: taskIDBox.get()) {
                throw OfflineQRVerificationError.redirectRejected(status: 302)
            }
            let nsErr = error as NSError
            throw OfflineQRVerificationError.transportFailure("\(nsErr.domain):\(nsErr.code)")
        }

        guard let http = response as? HTTPURLResponse else {
            throw OfflineQRVerificationError.invalidResponseShape
        }
        if redirectBlocker.consumeRedirectBlocked(taskIdentifier: taskIDBox.get()) || (300...399).contains(http.statusCode) {
            throw OfflineQRVerificationError.redirectRejected(status: http.statusCode)
        }

        var headerMap: [String: String] = [:]
        for (k, v) in http.allHeaderFields {
            if let ks = k as? String, let vs = v as? String {
                headerMap[ks] = vs
            }
        }
        return HTTPResponseData(statusCode: http.statusCode, headers: headerMap, body: data)
    }
}

/// Standalone offline QR login state-machine verifier.
/// Enforces explicit confirmation, session-ID pinning (stale responses cannot overwrite newer/active
/// sessions), complete credential-pair extraction, web-vs-listener identity consistency, and gated
/// persistence into a simulated `CredentialStore`.
final class OfflineQRProtocolVerifier: @unchecked Sendable {
    private let transport: OfflineQRTransport
    private let credentialStore: CredentialStore
    private let clock: @Sendable () -> Date
    private let deviceIdGenerator: @Sendable () -> String

    init(
        transport: OfflineQRTransport = OfflineQRTransport(),
        credentialStore: CredentialStore,
        clock: @escaping @Sendable () -> Date = { Date() },
        deviceIdGenerator: @escaping @Sendable () -> String = { "OFFLINE-QR-DEV-1" }
    ) {
        self.transport = transport
        self.credentialStore = credentialStore
        self.clock = clock
        self.deviceIdGenerator = deviceIdGenerator
    }

    func createSession() async throws -> OfflineQRSessionTicket {
        let response = try await transport.send(
            operation: .createSession,
            headers: webAuthHeaders(),
            body: try JSONSerialization.data(withJSONObject: ["client": "offline-qr-verifier"])
        )
        try validateNonSuccessStatus(response)
        guard let root = (try? JSONValue.parse(data: response.body))?.objectValue,
              let data = root["data"]?.objectValue,
              let sessionId = nonEmpty(data["sessionId"]?.stringValue),
              let qrRaw = nonEmpty(data["qrUrl"]?.stringValue),
              let qrURL = URL(string: qrRaw)
        else {
            throw OfflineQRVerificationError.invalidResponseShape
        }

        let ttlSeconds = data["expiresInSeconds"]?.intValue ?? 120
        guard ttlSeconds > 0 else {
            throw OfflineQRVerificationError.invalidResponseShape
        }
        return OfflineQRSessionTicket(
            sessionId: sessionId,
            qrPayloadURL: qrURL,
            expiresAt: clock().addingTimeInterval(TimeInterval(ttlSeconds))
        )
    }

    func verifyLogin(
        expectedAccountUid: String? = nil,
        maxPolls: Int = 5,
        shouldCancelAfterPoll: Int? = nil
    ) async throws -> OfflineQRVerificationOutcome {
        let ticket = try await createSession()
        return try await pollAndConfirm(
            ticket: ticket,
            activeSessionIdProvider: { ticket.sessionId },
            expectedAccountUid: expectedAccountUid,
            maxPolls: maxPolls,
            shouldCancelAfterPoll: shouldCancelAfterPoll
        )
    }

    /// Exposed separately so tests can supply an active-session provider that changes mid-flight
    /// (simulating a newer QR session superseding an older one before a late response arrives).
    func pollAndConfirm(
        ticket: OfflineQRSessionTicket,
        activeSessionIdProvider: @Sendable () -> String,
        expectedAccountUid: String? = nil,
        maxPolls: Int = 5,
        shouldCancelAfterPoll: Int? = nil
    ) async throws -> OfflineQRVerificationOutcome {
        guard maxPolls > 0 else {
            throw OfflineQRVerificationError.pollLimitExceeded
        }

        for pollIndex in 1...maxPolls {
            if let cancelPoll = shouldCancelAfterPoll, pollIndex > cancelPoll {
                throw OfflineQRVerificationError.cancelled
            }
            if clock() >= ticket.expiresAt {
                throw OfflineQRVerificationError.expired
            }
            if activeSessionIdProvider() != ticket.sessionId {
                throw OfflineQRVerificationError.staleSessionResponse(
                    expected: activeSessionIdProvider(),
                    received: ticket.sessionId
                )
            }

            let response = try await transport.send(
                operation: .pollSession,
                headers: webAuthHeaders(),
                body: try JSONSerialization.data(withJSONObject: ["sessionId": ticket.sessionId])
            )
            try validateNonSuccessStatus(response)

            guard let root = (try? JSONValue.parse(data: response.body))?.objectValue,
                  let data = root["data"]?.objectValue,
                  let statusRaw = data["status"]?.stringValue,
                  let state = OfflineQRPollState(rawValue: statusRaw)
            else {
                throw OfflineQRVerificationError.invalidResponseShape
            }

            // Always bind poll response back to the currently active session before handling state.
            let responseSessionId = nonEmpty(data["sessionId"]?.stringValue) ?? ticket.sessionId
            let currentActiveId = activeSessionIdProvider()
            guard responseSessionId == ticket.sessionId && currentActiveId == ticket.sessionId else {
                throw OfflineQRVerificationError.staleSessionResponse(
                    expected: currentActiveId,
                    received: responseSessionId
                )
            }

            switch state {
            case .waiting, .scanned:
                continue
            case .cancelled:
                throw OfflineQRVerificationError.cancelled
            case .expired:
                throw OfflineQRVerificationError.expired
            case .confirmed:
                let (accessToken, refreshToken) = try extractCompleteTokenPair(response: response, data: data)
                let webUid = nonEmpty(
                    data["webUid"]?.stringValue
                        ?? data["user"]?.objectValue?["uid"]?.stringValue
                )
                let listenerUid = try await fetchAndVerifyListenerIdentity(
                    accessToken: accessToken,
                    webUid: webUid,
                    expectedAccountUid: expectedAccountUid
                )

                // Re-check session currency right before writing to CredentialStore.
                let latestActiveId = activeSessionIdProvider()
                guard latestActiveId == ticket.sessionId else {
                    throw OfflineQRVerificationError.staleSessionResponse(
                        expected: latestActiveId,
                        received: ticket.sessionId
                    )
                }

                let existingDeviceId = try? credentialStore.load()?.deviceId
                let credentials = StoredCredentials(
                    accessToken: accessToken,
                    refreshToken: refreshToken,
                    deviceId: existingDeviceId ?? deviceIdGenerator(),
                    savedAt: isoTimestamp(clock())
                )
                do {
                    try credentialStore.save(credentials)
                } catch {
                    throw OfflineQRVerificationError.credentialSaveFailed
                }

                return OfflineQRVerificationOutcome(
                    sessionId: ticket.sessionId,
                    verifiedUid: listenerUid,
                    pollCount: pollIndex,
                    storedCredentials: credentials
                )
            }
        }

        throw OfflineQRVerificationError.pollLimitExceeded
    }

    private func validateNonSuccessStatus(_ response: HTTPResponseData) throws {
        if response.statusCode == 429 {
            throw OfflineQRVerificationError.rateLimited(status: 429)
        }
        guard (200...299).contains(response.statusCode) else {
            throw OfflineQRVerificationError.invalidResponseShape
        }
    }

    private func extractCompleteTokenPair(
        response: HTTPResponseData,
        data: [String: JSONValue]
    ) throws -> (accessToken: String, refreshToken: String) {
        let cookieTokens = parseSetCookiePairs(response.headerValue(forCaseInsensitiveName: "set-cookie"))
        let access = nonEmpty(
            response.headerValue(forCaseInsensitiveName: "x-jike-access-token")
                ?? data["x-jike-access-token"]?.stringValue
                ?? data["accessToken"]?.stringValue
                ?? cookieTokens["x-jike-access-token"]
        )
        let refresh = nonEmpty(
            response.headerValue(forCaseInsensitiveName: "x-jike-refresh-token")
                ?? data["x-jike-refresh-token"]?.stringValue
                ?? data["refreshToken"]?.stringValue
                ?? cookieTokens["x-jike-refresh-token"]
        )
        guard let access, let refresh else {
            throw OfflineQRVerificationError.incompleteCredentials
        }
        return (access, refresh)
    }

    private func fetchAndVerifyListenerIdentity(
        accessToken: String,
        webUid: String?,
        expectedAccountUid: String?
    ) async throws -> String {
        guard let webUid else {
            throw OfflineQRVerificationError.identityMismatch(webUid: nil, listenerUid: nil)
        }
        let response = try await transport.send(
            operation: .fetchListenerIdentity,
            headers: [
                "Content-Type": "application/json",
                "x-jike-access-token": accessToken,
            ],
            body: Data("{}".utf8)
        )
        try validateNonSuccessStatus(response)
        guard let root = (try? JSONValue.parse(data: response.body))?.objectValue else {
            throw OfflineQRVerificationError.invalidResponseShape
        }
        let listenerUid = nonEmpty(
            root["data"]?.objectValue?["uid"]?.stringValue
                ?? root["data"]?.objectValue?["user"]?.objectValue?["uid"]?.stringValue
        )
        guard let listenerUid, listenerUid == webUid else {
            throw OfflineQRVerificationError.identityMismatch(webUid: webUid, listenerUid: listenerUid)
        }
        if let expectedAccountUid, listenerUid != expectedAccountUid {
            throw OfflineQRVerificationError.identityMismatch(webUid: webUid, listenerUid: listenerUid)
        }
        return listenerUid
    }

    private func webAuthHeaders() -> [String: String] {
        [
            "Content-Type": "application/json",
            "Accept": "application/json",
            "Origin": "https://accounts.xiaoyuzhoufm.com",
            "Referer": "https://accounts.xiaoyuzhoufm.com/",
        ]
    }

    private func parseSetCookiePairs(_ header: String?) -> [String: String] {
        guard let header else { return [:] }
        var result: [String: String] = [:]
        for part in header.split(separator: ",") {
            let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let firstSegment = trimmed.split(separator: ";").first,
                  let eqIdx = firstSegment.firstIndex(of: "=")
            else { continue }
            let name = String(firstSegment[..<eqIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
            let value = String(firstSegment[firstSegment.index(after: eqIdx)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty && !value.isEmpty {
                result[name] = value
            }
        }
        return result
    }

    private func nonEmpty(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}
