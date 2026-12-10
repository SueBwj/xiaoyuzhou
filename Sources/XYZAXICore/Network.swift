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

    public var host: String {
        switch self {
        case .qrCreate, .qrPoll, .webGetMe:
            return "web-api.xiaoyuzhoufm.com"
        case .refreshToken, .profileGet, .historyList, .playbackProgressList, .userStatsGet, .playlistPull, .playlistPatch, .episodeGet, .playbackProgressUpdate, .inboxList, .topListGet, .editorPickList, .discoveryFeedList:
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
        }
    }

    public var method: String {
        switch self {
        case .qrCreate, .qrPoll, .refreshToken, .historyList, .playbackProgressList, .playlistPull, .playlistPatch, .playbackProgressUpdate, .inboxList, .editorPickList, .discoveryFeedList:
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
        case .qrCreate, .qrPoll, .webGetMe, .refreshToken, .profileGet, .historyList, .playbackProgressList, .playlistPull, .playlistPatch, .playbackProgressUpdate, .inboxList, .editorPickList, .discoveryFeedList:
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
        case .profileGet, .historyList, .playbackProgressList, .userStatsGet, .playlistPull, .playlistPatch, .episodeGet, .playbackProgressUpdate, .inboxList, .topListGet, .editorPickList, .discoveryFeedList:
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
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = timeoutSeconds
        config.timeoutIntervalForResource = timeoutSeconds
        if let protocolClasses {
            config.protocolClasses = protocolClasses
        }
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
