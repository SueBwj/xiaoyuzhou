import Foundation

/// Closed allowlist of the only Xiaoyuzhou HTTPS endpoints this tool can ever call.
/// Write endpoints for subscriptions, favorites, history, or playback progress are
/// intentionally absent and rejected by policy.
public enum AllowedOperation: String, CaseIterable, Sendable {
    case sendCode = "auth.send_code"
    case loginWithSMS = "auth.login_with_sms"
    case refreshToken = "auth.refresh_token"
    case subscriptions = "subscriptions.list"
    case favoriteEpisodes = "favorite_episodes.list"
    case favoriteComments = "favorite_comments.list"
    case playHistory = "play_history.list"
    case episodeProgress = "episode_progress.list"

    public var host: String {
        switch self {
        case .sendCode, .loginWithSMS:
            return "podcaster-api.xiaoyuzhoufm.com"
        case .refreshToken, .subscriptions, .favoriteEpisodes, .favoriteComments, .playHistory, .episodeProgress:
            return "api.xiaoyuzhoufm.com"
        }
    }

    public var path: String {
        switch self {
        case .sendCode: return "/v1/auth/send-code"
        case .loginWithSMS: return "/v1/auth/login-with-sms"
        case .refreshToken: return "/app_auth_tokens.refresh"
        case .subscriptions: return "/v1/subscription/list"
        case .favoriteEpisodes: return "/v1/favorite/list"
        case .favoriteComments: return "/v1/comment/collect/list"
        case .playHistory: return "/v1/episode-played/list-history"
        case .episodeProgress: return "/v1/playback-progress/list"
        }
    }

    public var method: String {
        "POST"
    }

    public var url: URL {
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        components.path = path
        // Force construction from static constants; components with static host/path never fail.
        return components.url!
    }

    public var isExportReadOperation: Bool {
        switch self {
        case .subscriptions, .favoriteEpisodes, .favoriteComments, .playHistory, .episodeProgress:
            return true
        case .sendCode, .loginWithSMS, .refreshToken:
            return false
        }
    }
}

public struct HTTPResponseData: Sendable {
    public let statusCode: Int
    public let headers: [String: String]
    public let body: Data

    public init(statusCode: Int, headers: [String: String], body: Data) {
        self.statusCode = statusCode
        self.headers = headers
        self.body = body
    }

    public func headerValue(forCaseInsensitiveName name: String) -> String? {
        let lower = name.lowercased()
        for (k, v) in headers where k.lowercased() == lower {
            return v
        }
        return nil
    }
}

public protocol HTTPTransport: Sendable {
    func send(
        operation: AllowedOperation,
        headers: [String: String],
        body: Data?
    ) async throws -> HTTPResponseData
}

/// Validates every outbound URLRequest against the closed host/scheme/method/path
/// allowlist and ensures no query string, fragment, userinfo, or traversal exists.
public enum NetworkPolicy {
    public static func validate(request: URLRequest, operation: AllowedOperation) throws {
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
        guard url.query == nil && url.fragment == nil else {
            throw ExporterError.disallowedRequest(operation: operation.rawValue, reason: "query_or_fragment_forbidden")
        }
        guard url.path == operation.path else {
            throw ExporterError.disallowedRequest(operation: operation.rawValue, reason: "disallowed_path")
        }
        let method = (request.httpMethod ?? "").uppercased()
        guard method == operation.method else {
            throw ExporterError.disallowedRequest(operation: operation.rawValue, reason: "disallowed_method")
        }
    }

    /// Validates an arbitrary URL + method against the closed allowlist.
    /// Rejects write endpoints, unknown hosts, non-HTTPS schemes, and proxy URLs.
    public static func resolveOperation(url: URL, method: String) throws -> AllowedOperation {
        guard url.scheme?.lowercased() == "https",
              url.user == nil,
              url.password == nil,
              url.port == nil,
              url.query == nil,
              url.fragment == nil
        else {
            throw ExporterError.disallowedRequest(operation: "unknown", reason: "invalid_url_components")
        }
        let host = url.host?.lowercased() ?? ""
        let path = url.path
        let upperMethod = method.uppercased()
        for candidate in AllowedOperation.allCases {
            if candidate.host == host && candidate.path == path && candidate.method == upperMethod {
                return candidate
            }
        }
        throw ExporterError.disallowedRequest(operation: path, reason: "endpoint_not_allowlisted")
    }
}

private final class RedirectBlockingDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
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
        // Never follow HTTP redirects.
        completionHandler(nil)
    }

    func consumeRedirectBlocked(taskIdentifier: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return redirectedTaskIDs.remove(taskIdentifier) != nil
    }
}

/// URLSession-based transport enforcing ephemeral storage, proxy disabling,
/// redirect blocking, and strict endpoint allowlisting.
public final class URLSessionTransport: HTTPTransport, @unchecked Sendable {
    private let session: URLSession
    private let delegate: RedirectBlockingDelegate
    public let configuration: URLSessionConfiguration

    public init(
        timeoutSeconds: TimeInterval = 20.0,
        protocolClasses: [AnyClass]? = nil
    ) {
        let config = URLSessionConfiguration.ephemeral
        // Explicitly disable all system/environment proxies.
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
        let del = RedirectBlockingDelegate()
        self.delegate = del
        self.configuration = config
        self.session = URLSession(configuration: config, delegate: del, delegateQueue: nil)
    }

    deinit {
        session.invalidateAndCancel()
    }

    public func send(
        operation: AllowedOperation,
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

        try NetworkPolicy.validate(request: request, operation: operation)

        let taskIDBox = TaskIDBox()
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
            throw ExporterError.transportFailure(
                operation: operation.rawValue,
                detail: sanitizeTransportError(error)
            )
        }
        return try processResponse(
            data: data,
            response: response,
            operation: operation,
            taskIdentifier: taskIDBox.get()
        )
    }

    private func processResponse(
        data: Data,
        response: URLResponse,
        operation: AllowedOperation,
        taskIdentifier: Int
    ) throws -> HTTPResponseData {
        guard let http = response as? HTTPURLResponse else {
            throw ExporterError.invalidResponseShape(operation: operation.rawValue)
        }
        if delegate.consumeRedirectBlocked(taskIdentifier: taskIdentifier) || (300...399).contains(http.statusCode) {
            throw ExporterError.redirectRejected(operation: operation.rawValue, status: http.statusCode)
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

private final class TaskIDBox: @unchecked Sendable {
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

private func sanitizeTransportError(_ error: Error) -> String {
    let nsErr = error as NSError
    return "\(nsErr.domain):\(nsErr.code)"
}
