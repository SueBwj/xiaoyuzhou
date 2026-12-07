import Foundation
import Security
@testable import XiaoyuzhouExporterCore

/// Faithful in-memory simulation of macOS Keychain SecItem operations for offline tests.
/// Enforces `kSecAttrSynchronizable == false` and supports fault injection.
final class FakeSecItemClient: KeychainItemOperations, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: [String: Any]] = [:]
    var forcedReadStatus: OSStatus?
    var forcedSaveStatus: OSStatus?
    var lastAddedAttributes: [String: Any]?
    var lastUpdatedAttributes: [String: Any]?

    private func key(for query: [String: Any]) -> String? {
        guard (query[kSecClass as String] as? String) == (kSecClassGenericPassword as String),
              let service = query[kSecAttrService as String] as? String,
              let account = query[kSecAttrAccount as String] as? String
        else {
            return nil
        }
        return "\(service)::\(account)"
    }

    private func isExplicitlyNonSynchronizable(_ dict: [String: Any]) -> Bool {
        guard let sync = dict[kSecAttrSynchronizable as String] as? Bool else {
            return false
        }
        return sync == false
    }

    func copyMatching(_ query: [String: Any]) -> (status: OSStatus, result: AnyObject?) {
        lock.lock()
        defer { lock.unlock() }
        if let forced = forcedReadStatus {
            return (forced, nil)
        }
        guard isExplicitlyNonSynchronizable(query), let k = key(for: query), let item = items[k] else {
            return (errSecItemNotFound, nil)
        }
        return (errSecSuccess, item[kSecValueData as String] as AnyObject?)
    }

    func add(_ attributes: [String: Any]) -> OSStatus {
        lock.lock()
        defer { lock.unlock() }
        lastAddedAttributes = attributes
        if let forced = forcedSaveStatus {
            return forced
        }
        guard isExplicitlyNonSynchronizable(attributes), let k = key(for: attributes) else {
            return errSecParam
        }
        if items[k] != nil {
            return errSecDuplicateItem
        }
        items[k] = attributes
        return errSecSuccess
    }

    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus {
        lock.lock()
        defer { lock.unlock() }
        lastUpdatedAttributes = attributes
        if let forced = forcedSaveStatus {
            return forced
        }
        guard isExplicitlyNonSynchronizable(query), let k = key(for: query) else {
            return errSecParam
        }
        guard var existing = items[k] else {
            return errSecItemNotFound
        }
        for (attrKey, attrVal) in attributes {
            existing[attrKey] = attrVal
        }
        items[k] = existing
        return errSecSuccess
    }

    func delete(_ query: [String: Any]) -> OSStatus {
        lock.lock()
        defer { lock.unlock() }
        guard let k = key(for: query), items.removeValue(forKey: k) != nil else {
            return errSecItemNotFound
        }
        return errSecSuccess
    }

    func seedRawData(_ data: Data, service: String = KeychainCredentialStore.defaultService, account: String = KeychainCredentialStore.defaultAccount) {
        lock.lock()
        defer { lock.unlock() }
        items["\(service)::\(account)"] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false,
            kSecValueData as String: data,
        ]
    }

    func rawStoredData(service: String = KeychainCredentialStore.defaultService, account: String = KeychainCredentialStore.defaultAccount) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return items["\(service)::\(account)"]?[kSecValueData as String] as? Data
    }
}

struct RecordedRequest: Sendable {
    let url: URL
    let method: String
    let headers: [String: String]
    let bodyData: Data?

    var bodyJSON: [String: Any]? {
        guard let bodyData, !bodyData.isEmpty else { return nil }
        return try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]
    }
}

enum MockProtocolResult: Sendable {
    case response(status: Int, headers: [String: String], body: Data)
    case redirect(status: Int, location: String)
    case error(NSError)
}

private final class MockProtocolState: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable (RecordedRequest) -> MockProtocolResult)?
    private var requests: [RecordedRequest] = []

    func reset(handler: @escaping @Sendable (RecordedRequest) -> MockProtocolResult) {
        lock.lock()
        self.handler = handler
        self.requests = []
        lock.unlock()
    }

    func appendAndGetHandler(_ req: RecordedRequest) -> (@Sendable (RecordedRequest) -> MockProtocolResult)? {
        lock.lock()
        requests.append(req)
        let h = handler
        lock.unlock()
        return h
    }

    func recordedRequests() -> [RecordedRequest] {
        lock.lock()
        defer { lock.unlock() }
        return requests
    }
}

/// Custom URLProtocol used inside real URLSessionTransport instances during offline tests.
/// Exercises real URLSession request validation, proxy dictionary settings, and redirect blocking.
final class MockURLProtocol: URLProtocol, @unchecked Sendable {
    private static let state = MockProtocolState()

    static func reset(handler: @escaping @Sendable (RecordedRequest) -> MockProtocolResult) {
        state.reset(handler: handler)
    }

    static func recordedRequests() -> [RecordedRequest] {
        state.recordedRequests()
    }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let bodyData = readStreamBody(request)
        let recorded = RecordedRequest(
            url: request.url!,
            method: request.httpMethod ?? "GET",
            headers: request.allHTTPHeaderFields ?? [:],
            bodyData: bodyData
        )
        let currentHandler = Self.state.appendAndGetHandler(recorded)

        guard let currentHandler else {
            client?.urlProtocol(self, didFailWithError: NSError(domain: "MockURLProtocol", code: -1))
            return
        }

        switch currentHandler(recorded) {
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
            let nextURL = URL(string: location)!
            let nextRequest = URLRequest(url: nextURL)
            client?.urlProtocol(self, wasRedirectedTo: nextRequest, redirectResponse: http)
            // Complete in case the delegate blocks redirect with nil.
            client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)

        case .error(let err):
            client?.urlProtocol(self, didFailWithError: err)
        }
    }

    override func stopLoading() {}

    private func readStreamBody(_ request: URLRequest) -> Data? {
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

final class FakeTerminalIO: TerminalIO, @unchecked Sendable {
    private let lock = NSLock()
    private var visibleInputs: [String]
    private var hiddenInputs: [String]
    private var _stdoutText = ""
    private var _stderrText = ""
    private var _hiddenPromptsCount = 0

    var stdoutText: String {
        lock.lock()
        defer { lock.unlock() }
        return _stdoutText
    }

    var stderrText: String {
        lock.lock()
        defer { lock.unlock() }
        return _stderrText
    }

    var hiddenPromptsCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _hiddenPromptsCount
    }

    init(visibleInputs: [String] = [], hiddenInputs: [String] = []) {
        self.visibleInputs = visibleInputs
        self.hiddenInputs = hiddenInputs
    }

    func writeStdout(_ text: String) {
        lock.lock()
        _stdoutText += text
        lock.unlock()
    }

    func writeStderr(_ text: String) {
        lock.lock()
        _stderrText += text
        lock.unlock()
    }

    func readVisibleLine(prompt: String) -> String? {
        lock.lock()
        _stderrText += prompt
        let next = visibleInputs.isEmpty ? nil : visibleInputs.removeFirst()
        lock.unlock()
        return next
    }

    func readHiddenLine(prompt: String) -> String? {
        lock.lock()
        _stderrText += prompt
        _hiddenPromptsCount += 1
        let next = hiddenInputs.isEmpty ? nil : hiddenInputs.removeFirst()
        lock.unlock()
        return next
    }
}

func jsonData(_ object: Any) -> Data {
    try! JSONSerialization.data(withJSONObject: object, options: [])
}

func makeTempDirectory(name: String = UUID().uuidString) -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("xyz-tests-\(name)", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}
