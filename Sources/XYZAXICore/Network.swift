import Foundation
import XiaoyuzhouExporterCore

/// Closed allowlist of HTTPS endpoints that `xyz-axi` may contact.
public enum XYZAXIOperation: String, CaseIterable, Sendable {
    case qrCreate = "auth.qr_create"
    case qrPoll = "auth.qr_poll"
    case webGetMe = "auth.web_get_me"
    case refreshToken = "auth.refresh_token"
    case profileGet = "profile.get"
    case historyList = "history.list"
    case playbackProgressList = "playback_progress.list"
    case userStatsGet = "user_stats.get"
    case playlistPull = "playlist.pull"
    case playlistPatch = "playlist.patch"
    case episodeGet = "episode.get"
    case playbackProgressUpdate = "playback_progress.update"
    case inboxList = "inbox.list"
    case topListGet = "recommendations.top_list"
    case editorPickList = "recommendations.editor_pick"
    case discoveryFeedList = "recommendations.discovery_feed"
    case commentPrimaryList = "comment.primary_list"
    case episodeTranscriptGet = "episode_transcript.get"

    public var host: String {
        switch self {
        case .qrCreate, .qrPoll, .webGetMe:
            return "web-api.xiaoyuzhoufm.com"
        case .refreshToken, .profileGet, .historyList, .playbackProgressList, .userStatsGet, .playlistPull, .playlistPatch, .episodeGet, .playbackProgressUpdate, .inboxList, .topListGet, .editorPickList, .discoveryFeedList, .commentPrimaryList, .episodeTranscriptGet:
            return "api.xiaoyuzhoufm.com"
        }
    }

    public var path: String {
        switch self {
        case .qrCreate: return "/v1/auth/qrcode/create"
        case .qrPoll: return "/v1/auth/qrcode/login"
        case .webGetMe: return "/web/user/get-me"
        case .refreshToken: return "/app_auth_tokens.refresh"
        case .profileGet: return "/v1/profile/get"
        case .historyList: return "/v1/episode-played/list-history"
        case .playbackProgressList: return "/v1/playback-progress/list"
        case .userStatsGet: return "/v1/user-stats/get"
        case .playlistPull: return "/v1/playlist/pull"
        case .playlistPatch: return "/v1/playlist/patch"
        case .episodeGet: return "/v1/episode/get"
        case .playbackProgressUpdate: return "/v1/playback-progress/update"
        case .inboxList: return "/v2/inbox/list"
        case .topListGet: return "/v1/top-list/get"
        case .editorPickList: return "/v1/editor-pick/list-history"
        case .discoveryFeedList: return "/v1/discovery-feed/list"
        case .commentPrimaryList: return "/v1/comment/list-primary"
        case .episodeTranscriptGet: return "/v1/episode-transcript/get"
        }
    }

    public var method: String {
        switch self {
        case .qrCreate, .qrPoll, .refreshToken, .historyList, .playbackProgressList, .playlistPull, .playlistPatch, .playbackProgressUpdate, .inboxList, .editorPickList, .discoveryFeedList, .commentPrimaryList, .episodeTranscriptGet:
            return "POST"
        case .webGetMe, .profileGet, .userStatsGet, .episodeGet, .topListGet:
            return "GET"
        }
    }

    public var allowedQueryParameters: [String] {
        switch self {
        case .userStatsGet: return ["uid"]
        case .episodeGet: return ["eid"]
        case .topListGet: return ["category"]
        case .qrCreate, .qrPoll, .webGetMe, .refreshToken, .profileGet, .historyList, .playbackProgressList, .playlistPull, .playlistPatch, .playbackProgressUpdate, .inboxList, .editorPickList, .discoveryFeedList, .commentPrimaryList, .episodeTranscriptGet:
            return []
        }
    }

    public var url: URL {
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        components.path = path
        return components.url!
    }

    public func url(queryItems: [URLQueryItem]) throws -> URL {
        guard !queryItems.isEmpty || !allowedQueryParameters.isEmpty else {
            return url
        }
        try XYZAXINetworkPolicy.validateQueryItems(queryItems, operation: self)
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        components.path = path
        components.queryItems = queryItems.isEmpty ? nil : queryItems
        guard let built = components.url else {
            throw ExporterError.disallowedRequest(operation: rawValue, reason: "invalid_query_url")
        }
        return built
    }

    public var isAppAuthenticatedOperation: Bool {
        switch self {
        case .profileGet, .historyList, .playbackProgressList, .userStatsGet, .playlistPull, .playlistPatch, .episodeGet, .playbackProgressUpdate, .inboxList, .topListGet, .editorPickList, .discoveryFeedList, .commentPrimaryList, .episodeTranscriptGet:
            return true
        case .qrCreate, .qrPoll, .webGetMe, .refreshToken:
            return false
        }
    }
}

public protocol XYZAXITransport: Sendable {
    func send(
        operation: XYZAXIOperation,
        queryItems: [URLQueryItem],
        headers: [String: String],
        body: Data?
    ) async throws -> HTTPResponseData
}

public extension XYZAXITransport {
    func send(
        operation: XYZAXIOperation,
        queryItems: [URLQueryItem],
        headers: [String: String],
        body: Data?
    ) async throws -> HTTPResponseData {
        guard queryItems.isEmpty else {
            throw ExporterError.disallowedRequest(operation: operation.rawValue, reason: "query_not_supported_by_transport")
        }
        return try await send(operation: operation, headers: headers, body: body)
    }
}

public extension XYZAXITransport {
    func send(
        operation: XYZAXIOperation,
        headers: [String: String],
        body: Data?
    ) async throws -> HTTPResponseData {
        try await send(operation: operation, queryItems: [], headers: headers, body: body)
    }
}

/// Validates every outbound URLRequest against the closed `xyz-axi` allowlist.
public enum XYZAXINetworkPolicy {
    public static let allowedTopListCategories: Set<String> = [
        "HOT_EPISODES_IN_24_HOURS",
        "SKYROCKET_EPISODES",
        "NEW_STAR_EPISODES",
    ]

    public static func isValidResourceID(_ value: String) -> Bool {
        guard !value.isEmpty, value.utf8.count <= 128 else { return false }
        return value.utf8.allSatisfy { byte in
            (65...90).contains(byte)
                || (97...122).contains(byte)
                || (48...57).contains(byte)
                || byte == 95
                || byte == 45
        }
    }

    public static func validateQueryItems(_ items: [URLQueryItem], operation: XYZAXIOperation) throws {
        let required = operation.allowedQueryParameters
        if required.isEmpty {
            guard items.isEmpty else {
                throw ExporterError.disallowedRequest(operation: operation.rawValue, reason: "query_or_fragment_forbidden")
            }
            return
        }
        guard items.count == required.count else {
            throw ExporterError.disallowedRequest(operation: operation.rawValue, reason: "invalid_query_parameters")
        }
        var seen: Set<String> = []
        for item in items {
            guard required.contains(item.name),
                  seen.insert(item.name).inserted,
                  let value = item.value?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !value.isEmpty
            else {
                throw ExporterError.disallowedRequest(operation: operation.rawValue, reason: "invalid_query_parameters")
            }
            if operation == .topListGet && !allowedTopListCategories.contains(value) {
                throw ExporterError.disallowedRequest(operation: operation.rawValue, reason: "invalid_query_parameters")
            }
            if item.name == "eid", (item.value != value || !isValidResourceID(value)) {
                throw ExporterError.disallowedRequest(operation: operation.rawValue, reason: "invalid_episode_query")
            }
        }
    }

    public static func validate(request: URLRequest, operation: XYZAXIOperation) throws {
        guard let url = request.url else {
            throw ExporterError.disallowedRequest(operation: operation.rawValue, reason: "missing_url")
        }
        guard url.scheme?.lowercased() == "https" else {
            throw ExporterError.disallowedRequest(operation: operation.rawValue, reason: "non_https_scheme")
        }
        guard url.user == nil && url.password == nil else {
            throw ExporterError.disallowedRequest(operation: operation.rawValue, reason: "userinfo_forbidden")
        }
        guard url.port == nil else {
            throw ExporterError.disallowedRequest(operation: operation.rawValue, reason: "explicit_port_forbidden")
        }
        guard url.host?.lowercased() == operation.host else {
            throw ExporterError.disallowedRequest(operation: operation.rawValue, reason: "disallowed_host")
        }
        guard url.fragment == nil else {
            throw ExporterError.disallowedRequest(operation: operation.rawValue, reason: "query_or_fragment_forbidden")
        }
        if operation.allowedQueryParameters.isEmpty {
            guard url.query == nil else {
                throw ExporterError.disallowedRequest(operation: operation.rawValue, reason: "query_or_fragment_forbidden")
            }
        } else {
            guard url.query != nil,
                  let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  let items = components.queryItems
            else {
                throw ExporterError.disallowedRequest(operation: operation.rawValue, reason: "invalid_query_parameters")
            }
            try validateQueryItems(items, operation: operation)
        }
        guard url.path == operation.path else {
            throw ExporterError.disallowedRequest(operation: operation.rawValue, reason: "disallowed_path")
        }
        let method = (request.httpMethod ?? "").uppercased()
        guard method == operation.method else {
            throw ExporterError.disallowedRequest(operation: operation.rawValue, reason: "disallowed_method")
        }
    }

    public static func resolveOperation(url: URL, method: String) throws -> XYZAXIOperation {
        guard url.scheme?.lowercased() == "https",
              url.user == nil,
              url.password == nil,
              url.port == nil,
              url.fragment == nil
        else {
            throw ExporterError.disallowedRequest(operation: "unknown", reason: "invalid_url_components")
        }
        let host = url.host?.lowercased() ?? ""
        let path = url.path
        let upperMethod = method.uppercased()
        for candidate in XYZAXIOperation.allCases {
            if candidate.host == host && candidate.path == path && candidate.method == upperMethod {
                var req = URLRequest(url: url)
                req.httpMethod = upperMethod
                try validate(request: req, operation: candidate)
                return candidate
            }
        }
        throw ExporterError.disallowedRequest(operation: path, reason: "endpoint_not_allowlisted")
    }
}

private final class AXIRedirectBlockingDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var redirectedTaskIDs: Set<Int> = []

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        lock.lock()
        redirectedTaskIDs.insert(task.taskIdentifier)
        lock.unlock()
        completionHandler(nil)
    }

    func consumeRedirectBlocked(taskIdentifier: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return redirectedTaskIDs.remove(taskIdentifier) != nil
    }
}

private final class AXITaskIDBox: @unchecked Sendable {
    private let lock = NSLock()
    private var id: Int = -1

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

private func makeHardenedEphemeralConfiguration(
    timeoutSeconds: TimeInterval,
    protocolClasses: [AnyClass]?
) -> URLSessionConfiguration {
    let config = URLSessionConfiguration.ephemeral
    config.connectionProxyDictionary = [:]
    config.httpCookieStorage = nil
    config.httpShouldSetCookies = false
    config.urlCache = nil
    config.urlCredentialStorage = nil
    config.httpAdditionalHeaders = nil
    config.timeoutIntervalForRequest = timeoutSeconds
    config.timeoutIntervalForResource = timeoutSeconds
    if let protocolClasses {
        config.protocolClasses = protocolClasses
    }
    return config
}

/// Ephemeral URLSession transport enforcing proxy disabling, cookie disabling,
/// redirect blocking, and strict endpoint allowlisting.
public final class XYZAXIURLSessionTransport: XYZAXITransport, @unchecked Sendable {
    private let session: URLSession
    private let delegate: AXIRedirectBlockingDelegate
    public let configuration: URLSessionConfiguration

    public init(
        timeoutSeconds: TimeInterval = 20.0,
        protocolClasses: [AnyClass]? = nil
    ) {
        let config = makeHardenedEphemeralConfiguration(
            timeoutSeconds: timeoutSeconds,
            protocolClasses: protocolClasses
        )
        let delegate = AXIRedirectBlockingDelegate()
        self.delegate = delegate
        self.configuration = config
        self.session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    }

    deinit {
        session.invalidateAndCancel()
    }

    public func send(
        operation: XYZAXIOperation,
        queryItems: [URLQueryItem],
        headers: [String: String],
        body: Data?
    ) async throws -> HTTPResponseData {
        let targetURL = try operation.url(queryItems: queryItems)
        var request = URLRequest(url: targetURL)
        request.httpMethod = operation.method
        request.httpShouldHandleCookies = false
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        request.httpBody = body

        try XYZAXINetworkPolicy.validate(request: request, operation: operation)

        let taskIDBox = AXITaskIDBox()
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await withCheckedThrowingContinuation { continuation in
                let dataTask = session.dataTask(with: request) { data, response, error in
                    if let error {
                        continuation.resume(throwing: error)
                        return
                    }
                    guard let response, let data else {
                        continuation.resume(throwing: ExporterError.invalidResponseShape(operation: operation.rawValue))
                        return
                    }
                    continuation.resume(returning: (data, response))
                }
                taskIDBox.set(dataTask.taskIdentifier)
                dataTask.resume()
            }
        } catch let err as ExporterError {
            throw err
        } catch {
            if delegate.consumeRedirectBlocked(taskIdentifier: taskIDBox.get()) {
                throw ExporterError.redirectRejected(operation: operation.rawValue, status: 302)
            }
            let nsErr = error as NSError
            throw ExporterError.transportFailure(
                operation: operation.rawValue,
                detail: "\(nsErr.domain):\(nsErr.code)"
            )
        }

        guard let http = response as? HTTPURLResponse else {
            throw ExporterError.invalidResponseShape(operation: operation.rawValue)
        }
        if delegate.consumeRedirectBlocked(taskIdentifier: taskIDBox.get()) || (300...399).contains(http.statusCode) {
            throw ExporterError.redirectRejected(operation: operation.rawValue, status: http.statusCode)
        }
        var headerMap: [String: String] = [:]
        for (key, value) in http.allHeaderFields {
            if let keyString = key as? String, let valueString = value as? String {
                headerMap[keyString] = valueString
            }
        }
        return HTTPResponseData(statusCode: http.statusCode, headers: headerMap, body: data)
    }
}

public protocol TranscriptCDNTransport: Sendable {
    func fetchTranscript(from url: URL) async throws -> Data
}

public enum TranscriptCDNError: Error, Sendable, Equatable {
    case payloadTooLarge(limitBytes: Int)
}

private final class TranscriptCDNDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private struct TaskState {
        let continuation: CheckedContinuation<Data, Error>
        var buffer = Data()
        var redirected = false
        var oversized = false
        var httpStatus: Int?
    }

    private let lock = NSLock()
    private let maxBytes: Int
    private var states: [Int: TaskState] = [:]
    static let operationName = "episode_transcript.cdn_download"

    init(maxBytes: Int) {
        self.maxBytes = maxBytes
    }

    func register(taskIdentifier: Int, continuation: CheckedContinuation<Data, Error>) {
        lock.lock()
        states[taskIdentifier] = TaskState(continuation: continuation)
        lock.unlock()
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        lock.lock()
        if var state = states[task.taskIdentifier] {
            state.redirected = true
            state.httpStatus = response.statusCode
            states[task.taskIdentifier] = state
        }
        lock.unlock()
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            return
        }
        var shouldCancelRedirect = false
        var shouldCancelOversize = false
        lock.lock()
        if var state = states[dataTask.taskIdentifier] {
            state.httpStatus = http.statusCode
            if (300...399).contains(http.statusCode) {
                state.redirected = true
                shouldCancelRedirect = true
            } else if http.expectedContentLength > Int64(maxBytes) {
                state.oversized = true
                shouldCancelOversize = true
            }
            states[dataTask.taskIdentifier] = state
        }
        lock.unlock()

        if shouldCancelRedirect || shouldCancelOversize {
            completionHandler(.cancel)
        } else {
            completionHandler(.allow)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        var cancelTask = false
        lock.lock()
        if var state = states[dataTask.taskIdentifier] {
            if state.oversized {
                cancelTask = true
            } else if state.buffer.count + data.count > maxBytes {
                state.oversized = true
                state.buffer.removeAll(keepingCapacity: false)
                states[dataTask.taskIdentifier] = state
                cancelTask = true
            } else {
                state.buffer.append(data)
                states[dataTask.taskIdentifier] = state
            }
        }
        lock.unlock()

        if cancelTask {
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let state = states.removeValue(forKey: task.taskIdentifier)
        lock.unlock()

        guard let state else { return }

        if state.redirected {
            state.continuation.resume(
                throwing: ExporterError.redirectRejected(
                    operation: Self.operationName,
                    status: state.httpStatus ?? 302
                )
            )
            return
        }
        if state.oversized {
            state.continuation.resume(throwing: TranscriptCDNError.payloadTooLarge(limitBytes: maxBytes))
            return
        }
        if let error {
            if let status = state.httpStatus, !(200...299).contains(status) {
                state.continuation.resume(
                    throwing: ExporterError.httpFailure(operation: Self.operationName, status: status)
                )
            } else {
                let nsErr = error as NSError
                state.continuation.resume(
                    throwing: ExporterError.transportFailure(
                        operation: Self.operationName,
                        detail: "\(nsErr.domain):\(nsErr.code)"
                    )
                )
            }
            return
        }
        guard let status = state.httpStatus else {
            state.continuation.resume(
                throwing: ExporterError.invalidResponseShape(operation: Self.operationName)
            )
            return
        }
        guard (200...299).contains(status) else {
            state.continuation.resume(
                throwing: ExporterError.httpFailure(operation: Self.operationName, status: status)
            )
            return
        }
        state.continuation.resume(returning: state.buffer)
    }
}

/// Independent, uncredentialed HTTPS downloader for transcript CDN URLs.
/// Disables proxies, cookies, caches, credential storage, and HTTP redirects,
/// enforces a 10 MiB ceiling, and never attaches account or device headers.
public final class XYZAXITranscriptCDNClient: TranscriptCDNTransport, @unchecked Sendable {
    public static let maxTranscriptBytes = 10 * 1024 * 1024
    public static let forbiddenHeaderNames: Set<String> = [
        "x-jike-access-token",
        "x-jike-refresh-token",
        "x-jike-device-id",
        "x-jike-device-properties",
        "authorization",
        "cookie",
        "local-time",
    ]

    private let session: URLSession
    private let delegate: TranscriptCDNDelegate
    public let configuration: URLSessionConfiguration

    public init(
        timeoutSeconds: TimeInterval = 30.0,
        maxBytes: Int = XYZAXITranscriptCDNClient.maxTranscriptBytes,
        protocolClasses: [AnyClass]? = nil
    ) {
        let config = makeHardenedEphemeralConfiguration(
            timeoutSeconds: timeoutSeconds,
            protocolClasses: protocolClasses
        )
        let delegate = TranscriptCDNDelegate(maxBytes: maxBytes)
        self.delegate = delegate
        self.configuration = config
        self.session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    }

    deinit {
        session.invalidateAndCancel()
    }

    public static func validateCDNURL(_ url: URL) throws {
        let op = TranscriptCDNDelegate.operationName
        guard url.scheme?.lowercased() == "https" else {
            throw ExporterError.disallowedRequest(operation: op, reason: "non_https_scheme")
        }
        guard url.user == nil && url.password == nil else {
            throw ExporterError.disallowedRequest(operation: op, reason: "userinfo_forbidden")
        }
        guard url.port == nil else {
            throw ExporterError.disallowedRequest(operation: op, reason: "explicit_port_forbidden")
        }
        guard let host = url.host?.lowercased(), !host.isEmpty else {
            throw ExporterError.disallowedRequest(operation: op, reason: "missing_host")
        }
        if isLocalOrPrivateHost(host) {
            throw ExporterError.disallowedRequest(operation: op, reason: "disallowed_private_host")
        }
    }

    private static func isLocalOrPrivateHost(_ host: String) -> Bool {
        if host == "localhost" || host == "::1" || host == "[::1]" || host == "0.0.0.0" {
            return true
        }
        let octets = host.split(separator: ".").compactMap { Int($0) }
        guard octets.count == 4, octets.allSatisfy({ (0...255).contains($0) }) else {
            return false
        }
        if octets[0] == 127 || octets[0] == 10 || octets[0] == 0 {
            return true
        }
        if octets[0] == 169 && octets[1] == 254 {
            return true
        }
        if octets[0] == 192 && octets[1] == 168 {
            return true
        }
        if octets[0] == 172 && (16...31).contains(octets[1]) {
            return true
        }
        return false
    }

    public func fetchTranscript(from url: URL) async throws -> Data {
        try Self.validateCDNURL(url)
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Xiaoyuzhou/2.99.1(android 28)", forHTTPHeaderField: "User-Agent")

        let headerKeys = Set((request.allHTTPHeaderFields ?? [:]).keys.map { $0.lowercased() })
        if !headerKeys.isDisjoint(with: Self.forbiddenHeaderNames) {
            throw ExporterError.disallowedRequest(
                operation: TranscriptCDNDelegate.operationName,
                reason: "credential_header_forbidden"
            )
        }

        return try await withCheckedThrowingContinuation { continuation in
            let task = session.dataTask(with: request)
            delegate.register(taskIdentifier: task.taskIdentifier, continuation: continuation)
            task.resume()
        }
    }
}
