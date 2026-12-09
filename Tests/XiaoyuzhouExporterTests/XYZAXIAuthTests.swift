import CoreImage
import Foundation
import Security
import Testing
@testable import XiaoyuzhouExporterCore
@testable import XYZAXICore

private final class AXIMockProtocolState: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable (RecordedRequest) -> MockProtocolResult)?
    private var requests: [RecordedRequest] = []

    func reset(handler: @escaping @Sendable (RecordedRequest) -> MockProtocolResult) {
        lock.lock()
        self.handler = handler
        self.requests = []
        lock.unlock()
    }

    func record(_ request: RecordedRequest) -> (@Sendable (RecordedRequest) -> MockProtocolResult)? {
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

private final class XYZAXIMockURLProtocol: URLProtocol, @unchecked Sendable {
    private static let state = AXIMockProtocolState()

    static func reset(handler: @escaping @Sendable (RecordedRequest) -> MockProtocolResult) {
        state.reset(handler: handler)
    }

    static func recordedRequests() -> [RecordedRequest] {
        state.snapshot()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let recorded = RecordedRequest(
            url: request.url!,
            method: request.httpMethod ?? "GET",
            headers: request.allHTTPHeaderFields ?? [:],
            bodyData: readBody(request)
        )
        guard let handler = Self.state.record(recorded) else {
            client?.urlProtocol(self, didFailWithError: NSError(domain: "XYZAXIMockURLProtocol", code: -1))
            return
        }
        switch handler(recorded) {
        case .response(let status, let headers, let body):
            let http = HTTPURLResponse(url: recorded.url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        case .redirect(let status, let location):
            let http = HTTPURLResponse(url: recorded.url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Location": location])!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: URL(string: location)!), redirectResponse: http)
            client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
        case .error(let err):
            client?.urlProtocol(self, didFailWithError: err)
        }
    }

    override func stopLoading() {}

    private func readBody(_ request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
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

private final class AXIVirtualClock: @unchecked Sendable {
    private let lock = NSLock()
    private var instant = ContinuousClock.now
    var now: ContinuousClock.Instant { lock.withLock { instant } }
    func advance(to target: ContinuousClock.Instant) { lock.withLock { instant = target } }
}

private final class StubTerminalIO: TerminalIO, @unchecked Sendable {
    let hasPrivateTerminal: Bool
    private let lock = NSLock()
    private var visibleLines: [String]
    private var stdoutBuffer = ""
    private var stderrBuffer = ""

    init(hasPrivateTerminal: Bool = true, visibleLines: [String] = []) {
        self.hasPrivateTerminal = hasPrivateTerminal
        self.visibleLines = visibleLines
    }

    var stderrText: String { lock.withLock { stderrBuffer } }

    func writeStdout(_ text: String) { lock.withLock { stdoutBuffer += text } }
    func writeStderr(_ text: String) { lock.withLock { stderrBuffer += text } }
    func readVisibleLine(prompt: String) -> String? {
        writeStderr(prompt)
        return lock.withLock {
            visibleLines.isEmpty ? nil : visibleLines.removeFirst()
        }
    }
    func readHiddenLine(prompt: String) -> String? { nil }
}

private final class CountingKeychainOperations: KeychainItemOperations, @unchecked Sendable {
    private let lock = NSLock()
    private let base: FakeSecItemClient
    private var copyMatchingCalls = 0
    private var deleteCalls = 0
    var forcedDeleteStatus: OSStatus?

    init(_ base: FakeSecItemClient) {
        self.base = base
    }

    var readCount: Int { lock.withLock { copyMatchingCalls } }
    var removeCount: Int { lock.withLock { deleteCalls } }

    func resetCounts() {
        lock.withLock {
            copyMatchingCalls = 0
            deleteCalls = 0
        }
    }

    func copyMatching(_ query: [String: Any]) -> (status: OSStatus, result: AnyObject?) {
        lock.withLock { copyMatchingCalls += 1 }
        return base.copyMatching(query)
    }

    func add(_ attributes: [String: Any]) -> OSStatus { base.add(attributes) }
    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus { base.update(query, attributes: attributes) }
    func delete(_ query: [String: Any]) -> OSStatus {
        lock.withLock { deleteCalls += 1 }
        if let forced = forcedDeleteStatus {
            return forced
        }
        return base.delete(query)
    }
}

private func parseJSON(_ output: String) throws -> [String: Any] {
    try #require(JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any])
}

@Suite("XIAO-57 auth and live smoke foundation", .serialized)
struct XYZAXIAuthTests {
    private func withTempDir(_ body: (URL) async throws -> Void) async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("xyz-axi-auth-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }
        try await body(dir)
    }

    @Test("Allowlist permits only pinned auth/profile/content endpoints and transport blocks proxies, cookies, and redirects")
    func networkPolicyAndTransportHardening() async throws {
        let pinned: [(op: XYZAXIOperation, url: String, method: String)] = [
            (.qrCreate, "https://web-api.xiaoyuzhoufm.com/v1/auth/qrcode/create", "POST"),
            (.qrPoll, "https://web-api.xiaoyuzhoufm.com/v1/auth/qrcode/login", "POST"),
            (.webGetMe, "https://web-api.xiaoyuzhoufm.com/web/user/get-me", "GET"),
            (.refreshToken, "https://api.xiaoyuzhoufm.com/app_auth_tokens.refresh", "POST"),
            (.profileGet, "https://api.xiaoyuzhoufm.com/v1/profile/get", "GET"),
            (.historyList, "https://api.xiaoyuzhoufm.com/v1/episode-played/list-history", "POST"),
            (.playbackProgressList, "https://api.xiaoyuzhoufm.com/v1/playback-progress/list", "POST"),
            (.userStatsGet, "https://api.xiaoyuzhoufm.com/v1/user-stats/get?uid=u1", "GET"),
            (.playlistPull, "https://api.xiaoyuzhoufm.com/v1/playlist/pull", "POST"),
            (.playlistPatch, "https://api.xiaoyuzhoufm.com/v1/playlist/patch", "POST"),
            (.episodeGet, "https://api.xiaoyuzhoufm.com/v1/episode/get?eid=e1", "GET"),
            (.playbackProgressUpdate, "https://api.xiaoyuzhoufm.com/v1/playback-progress/update", "POST"),
            (.inboxList, "https://api.xiaoyuzhoufm.com/v2/inbox/list", "POST"),
            (.topListGet, "https://api.xiaoyuzhoufm.com/v1/top-list/get?category=HOT_EPISODES_IN_24_HOURS", "GET"),
            (.editorPickList, "https://api.xiaoyuzhoufm.com/v1/editor-pick/list-history", "POST"),
            (.discoveryFeedList, "https://api.xiaoyuzhoufm.com/v1/discovery-feed/list", "POST"),
            (.commentPrimaryList, "https://api.xiaoyuzhoufm.com/v1/comment/list-primary", "POST"),
            (.episodeTranscriptGet, "https://api.xiaoyuzhoufm.com/v1/episode-transcript/get", "POST"),
        ]
        #expect(pinned.count == XYZAXIOperation.allCases.count)
        for entry in pinned {
            let url = try #require(URL(string: entry.url))
            var req = URLRequest(url: url)
            req.httpMethod = entry.method
            try XYZAXINetworkPolicy.validate(request: req, operation: entry.op)
            #expect(try XYZAXINetworkPolicy.resolveOperation(url: url, method: entry.method) == entry.op)
        }

        let mismatchedValidation: [(XYZAXIOperation, String, String)] = [
            (.profileGet, "https://web-api.xiaoyuzhoufm.com/v1/profile/get", "GET"),
            (.profileGet, "https://api.xiaoyuzhoufm.com/v1/profile/get", "POST"),
            (.qrCreate, "https://web-api.xiaoyuzhoufm.com/v1/auth/qrcode/login", "POST"),
            (.webGetMe, "https://web-api.xiaoyuzhoufm.com/web/user/get-me?x=1", "GET"),
            (.refreshToken, "http://api.xiaoyuzhoufm.com/app_auth_tokens.refresh", "POST"),
            (.profileGet, "https://api.xiaoyuzhoufm.com:443/v1/profile/get", "GET"),
            (.profileGet, "https://user:pass@api.xiaoyuzhoufm.com/v1/profile/get", "GET"),
            (.userStatsGet, "https://api.xiaoyuzhoufm.com/v1/user-stats/get", "GET"),
            (.userStatsGet, "https://api.xiaoyuzhoufm.com/v1/user-stats/get?uid=", "GET"),
            (.userStatsGet, "https://api.xiaoyuzhoufm.com/v1/user-stats/get?uid=u1&extra=1", "GET"),
            (.episodeGet, "https://api.xiaoyuzhoufm.com/v1/episode/get", "GET"),
            (.episodeGet, "https://api.xiaoyuzhoufm.com/v1/episode/get?eid=%20", "GET"),
            (.historyList, "https://api.xiaoyuzhoufm.com/v1/episode-played/list-history?limit=10", "POST"),
            (.playlistPull, "https://api.xiaoyuzhoufm.com/v1/playlist/pull?x=1", "POST"),
            (.playlistPatch, "https://api.xiaoyuzhoufm.com/v1/playlist/patch", "GET"),
            (.playlistPatch, "https://api.xiaoyuzhoufm.com/v1/playlist/patch?x=1", "POST"),
            (.playbackProgressUpdate, "https://api.xiaoyuzhoufm.com/v1/playback-progress/update", "GET"),
            (.playbackProgressUpdate, "https://api.xiaoyuzhoufm.com/v1/playback-progress/update?x=1", "POST"),
        ]
        for (op, rawURL, method) in mismatchedValidation {
            var badReq = URLRequest(url: try #require(URL(string: rawURL)))
            badReq.httpMethod = method
            #expect(throws: ExporterError.self) {
                try XYZAXINetworkPolicy.validate(request: badReq, operation: op)
            }
        }

        let forbidden: [(String, String)] = [
            ("https://api.xiaoyuzhoufm.com/v1/playlist/push", "POST"),
            ("https://api.xiaoyuzhoufm.com/v1/playlist/patch", "GET"),
            ("https://api.xiaoyuzhoufm.com/v1/playback-progress/update", "GET"),
            ("https://api.xiaoyuzhoufm.com/v1/subscription/update", "POST"),
            ("https://api.xiaoyuzhoufm.com/v1/profile/get", "POST"),
            ("https://web-api.xiaoyuzhoufm.com/v1/auth/qrcode/create", "GET"),
            ("https://podcaster-api.xiaoyuzhoufm.com/v1/auth/qrcode/create", "POST"),
            ("https://accounts.xiaoyuzhoufm.com/api/qr/create", "POST"),
            ("http://web-api.xiaoyuzhoufm.com/v1/auth/qrcode/create", "POST"),
            ("https://api.xiaoyuzhoufm.com/v1/profile/get?uid=1", "GET"),
            ("https://api.xiaoyuzhoufm.com:8443/v1/profile/get", "GET"),
            ("https://user:pass@api.xiaoyuzhoufm.com/v1/profile/get", "GET"),
        ]
        for (raw, method) in forbidden {
            #expect(throws: ExporterError.self) {
                _ = try XYZAXINetworkPolicy.resolveOperation(url: URL(string: raw)!, method: method)
            }
        }

        let transport = XYZAXIURLSessionTransport(protocolClasses: [XYZAXIMockURLProtocol.self])
        #expect(transport.configuration.connectionProxyDictionary as? [String: AnyHashable] == [:])
        #expect(transport.configuration.httpCookieStorage == nil)
        #expect(transport.configuration.httpShouldSetCookies == false)
        #expect(transport.configuration.urlCache == nil)
        #expect(transport.configuration.urlCredentialStorage == nil)

        XYZAXIMockURLProtocol.reset { _ in
            .redirect(status: 302, location: "https://evil.example/steal")
        }
        do {
            _ = try await transport.send(operation: .profileGet, headers: [:], body: nil)
            Issue.record("Expected redirect to be rejected")
        } catch let err as ExporterError {
            #expect(err.code == "redirect_rejected")
        }
        let requests = XYZAXIMockURLProtocol.recordedRequests()
        #expect(requests.count == 1)
        #expect(requests[0].url.host == "api.xiaoyuzhoufm.com")
    }

    @Test("TerminalQR encodes scannable QR codes verified by CoreImage detector")
    func terminalQREncodesValidQRCode() throws {
        let payloads = [
            "https://h5.xiaoyuzhoufm.com/oauth?qrcode_id=abc123",
            "https://accounts.xiaoyuzhoufm.com/oauth?qrcode_id=" + String(repeating: "x", count: 70),
            "https://accounts.xiaoyuzhoufm.com/oauth?qrcode_id=" + String(repeating: "v", count: 145),
        ]
        let detector = try #require(CIDetector(ofType: CIDetectorTypeQRCode, context: nil, options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]))

        for payload in payloads {
            let matrix = try TerminalQR.encode(Array(payload.utf8))
            let size = matrix.size
            // Verify horizontal & vertical timing patterns remain intact (alternating starting with dark at index 8).
            for i in 8..<(size - 8) {
                #expect(matrix[6, i] == (i % 2 == 0), "Horizontal timing pattern corrupted at col \(i) for size \(size)")
                #expect(matrix[i, 6] == (i % 2 == 0), "Vertical timing pattern corrupted at row \(i) for size \(size)")
            }
            // Verify Copy 1 (top-left) and Copy 2 (bottom-left + top-right) format-info modules agree bit-for-bit.
            for i in 0..<15 {
                let copy1: Bool
                if i < 6 {
                    copy1 = matrix[8, i]
                } else if i < 8 {
                    copy1 = matrix[8, i + 1]
                } else if i == 8 {
                    copy1 = matrix[7, 8]
                } else {
                    copy1 = matrix[14 - i, 8]
                }
                let copy2 = i < 7 ? matrix[size - 1 - i, 8] : matrix[8, size - 15 + i]
                #expect(copy1 == copy2, "Format info mismatch at bit index \(i) for size \(size)")
            }
            if payload.utf8.count > 180 {
                #expect(size == 57) // Version 10
            }

            let rendered = TerminalQR.renderTerminal(matrix, quietZone: 2)
            #expect(rendered.contains("█") || rendered.contains("▀") || rendered.contains("▄"))

            let scale = 6
            let quiet = 4
            let imgSize = (matrix.size + quiet * 2) * scale
            let colorSpace = CGColorSpaceCreateDeviceGray()
            let ctx = try #require(CGContext(
                data: nil,
                width: imgSize,
                height: imgSize,
                bitsPerComponent: 8,
                bytesPerRow: imgSize,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.none.rawValue
            ))
            ctx.setFillColor(gray: 1.0, alpha: 1.0)
            ctx.fill(CGRect(x: 0, y: 0, width: imgSize, height: imgSize))
            ctx.setFillColor(gray: 0.0, alpha: 1.0)
            for r in 0..<matrix.size {
                for c in 0..<matrix.size where matrix[r, c] {
                    let rect = CGRect(
                        x: (c + quiet) * scale,
                        y: (matrix.size - 1 - r + quiet) * scale,
                        width: scale,
                        height: scale
                    )
                    ctx.fill(rect)
                }
            }
            let cgImage = try #require(ctx.makeImage())
            let features = detector.features(in: CIImage(cgImage: cgImage)).compactMap { ($0 as? CIQRCodeFeature)?.messageString }
            #expect(features == [payload])
        }

        #expect(throws: TerminalQR.Failure.payloadTooLong) {
            _ = try TerminalQR.encode([UInt8](repeating: 65, count: 250))
        }
    }

    @Test("auth login requires local TTY, rejects sensitive CLI arguments, and preserves Keychain isolation")
    func nonTTYAndArgumentGuards() async throws {
        try await withTempDir { dir in
            let secItem = FakeSecItemClient()
            let transport = XYZAXIURLSessionTransport(protocolClasses: [XYZAXIMockURLProtocol.self])
            XYZAXIMockURLProtocol.reset { _ in
                Issue.record("Network should never be contacted on non-TTY or validation error")
                return .response(status: 500, headers: [:], body: Data())
            }

            let nonTTYDeps = AuthServiceDependencies(
                io: StubTerminalIO(hasPrivateTerminal: false),
                transport: transport,
                keychainOperations: secItem,
                coordinationDirectory: dir,
                environment: [:]
            )
            let nonTTYResult = await CLI.runAsync(["auth", "login", "--format", "json"], dependencies: nonTTYDeps)
            #expect(nonTTYResult.exitCode == 1)
            let nonTTYJSON = try parseJSON(nonTTYResult.output)
            #expect(nonTTYJSON["code"] as? String == "TTY_REQUIRED")
            #expect(XYZAXIMockURLProtocol.recordedRequests().isEmpty)

            let marker = "SENSITIVE_PHONE_13800138000"
            let ttyDeps = AuthServiceDependencies(
                io: StubTerminalIO(hasPrivateTerminal: true),
                transport: transport,
                keychainOperations: secItem,
                coordinationDirectory: dir,
                environment: [:]
            )
            for badArgs in [
                ["auth", "login", marker],
                ["auth", "login", "--use-app-code"],
                ["auth", "login", "--access-token", marker],
                ["auth", "status", marker],
                ["auth", "logout", marker],
                ["auth", "unknown"],
            ] {
                let res = await CLI.runAsync(badArgs, dependencies: ttyDeps)
                #expect(res.exitCode == 2)
                #expect(res.output.contains("VALIDATION_ERROR"))
                #expect(!res.output.contains(marker))
            }

            for invalidService in ["bad service/name", "valid.service\n", "\nvalid.service", ""] {
                let badServiceDeps = AuthServiceDependencies(
                    io: StubTerminalIO(hasPrivateTerminal: true),
                    transport: transport,
                    keychainOperations: secItem,
                    coordinationDirectory: dir,
                    environment: [KeychainConfiguration.serviceEnvVar: invalidService]
                )
                let badServiceRes = await CLI.runAsync(["auth", "status", "--format", "json"], dependencies: badServiceDeps)
                #expect(badServiceRes.exitCode == 2)
                #expect(badServiceRes.output.contains("VALIDATION_ERROR"))
                #expect(!badServiceRes.output.contains("bad service/name"))
                #expect(!badServiceRes.output.contains("valid.service"))
            }
            #expect(XYZAXIMockURLProtocol.recordedRequests().isEmpty)
        }
    }

    @Test("QR login saves non-synchronizable isolated Keychain item, cross-verifies identity, and status/logout work cleanly")
    func qrLoginThenStatusThenLogoutRoundTrip() async throws {
        try await withTempDir { dir in
            let secItem = FakeSecItemClient()
            let countingOps = CountingKeychainOperations(secItem)
            let defaultCreds = StoredCredentials(
                accessToken: "DEFAULT_ACCESS_DO_NOT_TOUCH",
                refreshToken: "DEFAULT_REFRESH_DO_NOT_TOUCH",
                deviceId: "DEFAULT-DEV",
                savedAt: "2026-12-08T00:00:00Z"
            )
            try KeychainCredentialStore(service: KeychainConfiguration.defaultService, account: KeychainConfiguration.defaultAccount, operations: secItem).save(defaultCreds)

            let isolatedService = "com.suebwj.xiaoyuzhou.axi.test-isolated"
            let transport = XYZAXIURLSessionTransport(protocolClasses: [XYZAXIMockURLProtocol.self])
            let clock = AXIVirtualClock()

            final class PollCounter: @unchecked Sendable {
                private let lock = NSLock()
                private var count = 0
                func next() -> Int { lock.withLock { count += 1; return count } }
            }
            let pollCounter = PollCounter()

            XYZAXIMockURLProtocol.reset { req in
                switch req.url.path {
                case "/v1/auth/qrcode/create":
                    return .response(status: 200, headers: [:], body: jsonData([
                        "id": "qr-live-1",
                        "url": "https://h5.xiaoyuzhoufm.com/oauth?qrcode_id=qr-live-1",
                    ]))
                case "/v1/auth/qrcode/login":
                    let attempt = pollCounter.next()
                    if attempt == 1 {
                        return .response(status: 200, headers: [:], body: jsonData(["status": "WAITTING"]))
                    }
                    if attempt == 2 {
                        return .response(status: 200, headers: [:], body: jsonData(["status": "SCANNED"]))
                    }
                    return .response(
                        status: 200,
                        headers: [
                            "x-jike-access-token": "QR_SECRET_ACCESS_1",
                            "x-jike-refresh-token": "QR_SECRET_REFRESH_1",
                        ],
                        body: jsonData(["status": "USED"])
                    )
                case "/web/user/get-me":
                    #expect(req.headers["x-jike-access-token"] == "QR_SECRET_ACCESS_1")
                    return .response(status: 200, headers: [:], body: jsonData(["data": ["uid": "UID_MATCHED_1", "nickname": "PrivateName"]]))
                case "/v1/profile/get":
                    #expect(req.headers["x-jike-access-token"] == "QR_SECRET_ACCESS_1")
                    #expect(req.headers["x-jike-device-id"] == "RANDOM-DEVICE-UUID-1")
                    return .response(status: 200, headers: [:], body: jsonData(["data": ["uid": "UID_MATCHED_1", "nickname": "PrivateName"]]))
                default:
                    return .response(status: 404, headers: [:], body: Data())
                }
            }

            let io = StubTerminalIO(hasPrivateTerminal: true)
            let deps = AuthServiceDependencies(
                io: io,
                transport: transport,
                keychainOperations: countingOps,
                coordinationDirectory: dir,
                environment: [KeychainConfiguration.serviceEnvVar: isolatedService],
                deviceIdGenerator: { "RANDOM-DEVICE-UUID-1" },
                clock: { Date(timeIntervalSince1970: 1_765_000_000) },
                monotonicNow: { clock.now },
                monotonicSleep: { clock.advance(to: $0) }
            )

            countingOps.resetCounts()
            let loginRes = await CLI.runAsync(["auth", "login", "--format", "json"], dependencies: deps)
            #expect(loginRes.exitCode == 0)
            #expect(countingOps.readCount == 1)
            let loginJSON = try parseJSON(loginRes.output)
            #expect(loginJSON["mode"] as? String == "qr")
            #expect(loginJSON["status"] as? String == "session_established")
            #expect(loginJSON["keychain_synchronizable"] as? Bool == false)
            for secret in ["QR_SECRET_ACCESS_1", "QR_SECRET_REFRESH_1", "RANDOM-DEVICE-UUID-1", "PrivateName", "UID_MATCHED_1"] {
                #expect(!loginRes.output.contains(secret))
                #expect(!io.stderrText.contains(secret))
            }
            #expect(io.stderrText.contains("https://h5.xiaoyuzhoufm.com/oauth?qrcode_id=qr-live-1"))

            let qrRequests = XYZAXIMockURLProtocol.recordedRequests()
            #expect(qrRequests.map(\.url.path) == [
                "/v1/auth/qrcode/create",
                "/v1/auth/qrcode/login",
                "/v1/auth/qrcode/login",
                "/v1/auth/qrcode/login",
                "/web/user/get-me",
                "/v1/profile/get",
            ])
            for qrWebReq in qrRequests.prefix(4) {
                let lower = Dictionary(uniqueKeysWithValues: qrWebReq.headers.map { ($0.key.lowercased(), $0.value) })
                #expect(lower["x-jike-access-token"] == nil)
                #expect(lower["x-jike-refresh-token"] == nil)
                #expect(lower["x-jike-device-id"] == nil)
                #expect(lower["x-midway-app-id"] == LiveQRAuthTransport.midwayAppID)
            }

            let added = try #require(secItem.lastAddedAttributes)
            #expect((added[kSecAttrSynchronizable as String] as? Bool) == false)
            #expect((added[kSecAttrAccessible as String] as? String) == (kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String))

            let stateText = try String(contentsOf: dir.appendingPathComponent("state"), encoding: .utf8)
            for secret in ["QR_SECRET_ACCESS_1", "QR_SECRET_REFRESH_1", "RANDOM-DEVICE-UUID-1", "UID_MATCHED_1"] {
                #expect(!stateText.contains(secret))
            }

            // Process B: auth status reuses Keychain with a single read and executes minimal probe (TOON & JSON equivalent).
            XYZAXIMockURLProtocol.reset { req in
                #expect(req.url.path == "/v1/profile/get")
                #expect(req.headers["x-jike-access-token"] == "QR_SECRET_ACCESS_1")
                return .response(status: 200, headers: [:], body: jsonData(["data": ["uid": "UID_MATCHED_1", "nickname": "PrivateName"]]))
            }
            countingOps.resetCounts()
            let statusJSONRes = await CLI.runAsync(["--format", "json", "auth", "status"], dependencies: deps)
            #expect(statusJSONRes.exitCode == 0)
            #expect(countingOps.readCount == 1)
            let statusJSON = try parseJSON(statusJSONRes.output)
            #expect(statusJSON["authenticated"] as? Bool == true)
            #expect(statusJSON["status"] as? String == "authenticated")
            #expect(statusJSON["probe"] as? String == "ok")
            #expect(statusJSON["refreshed"] as? Bool == false)
            #expect(statusJSON["uid_present"] as? Bool == true)
            #expect(statusJSON["keychain_synchronizable"] as? Bool == false)
            for secret in ["QR_SECRET_ACCESS_1", "QR_SECRET_REFRESH_1", "RANDOM-DEVICE-UUID-1", "PrivateName", "UID_MATCHED_1"] {
                #expect(!statusJSONRes.output.contains(secret))
            }

            let statusTOONRes = await CLI.runAsync(["auth", "status"], dependencies: deps)
            #expect(statusTOONRes.exitCode == 0)
            #expect(statusTOONRes.output.contains("authenticated: true"))
            #expect(statusTOONRes.output.contains("probe: ok"))

            // Process C: auth logout removes only isolated item directly via delete() with revocation: local_only.
            XYZAXIMockURLProtocol.reset { _ in
                Issue.record("Logout must not make network requests")
                return .response(status: 500, headers: [:], body: Data())
            }
            countingOps.resetCounts()
            let logoutRes = await CLI.runAsync(["auth", "logout", "--format", "json"], dependencies: deps)
            #expect(logoutRes.exitCode == 0)
            #expect(countingOps.readCount == 0)
            #expect(countingOps.removeCount == 1)
            let logoutJSON = try parseJSON(logoutRes.output)
            #expect(logoutJSON["authenticated"] as? Bool == false)
            #expect(logoutJSON["status"] as? String == "logged_out")
            #expect(logoutJSON["had_session"] as? Bool == true)
            #expect(logoutJSON["revocation"] as? String == "local_only")
            #expect(XYZAXIMockURLProtocol.recordedRequests().isEmpty)

            // Keychain delete failure reports CREDENTIAL_SAVE_FAILED without claiming logged_out.
            countingOps.forcedDeleteStatus = errSecIO
            let failedLogout = await CLI.runAsync(["auth", "logout", "--format", "json"], dependencies: deps)
            #expect(failedLogout.exitCode == 1)
            let failedLogoutJSON = try parseJSON(failedLogout.output)
            #expect(failedLogoutJSON["code"] as? String == "CREDENTIAL_SAVE_FAILED")
            countingOps.forcedDeleteStatus = nil

            // Default Keychain service remains untouched.
            let defaultLoaded = try KeychainCredentialStore(service: KeychainConfiguration.defaultService, account: KeychainConfiguration.defaultAccount, operations: secItem).load()
            #expect(defaultLoaded == defaultCreds)

            // Subsequent auth status sees not_logged_in with zero network requests.
            let afterStatusRes = await CLI.runAsync(["auth", "status", "--format", "json"], dependencies: deps)
            #expect(afterStatusRes.exitCode == 0)
            let afterJSON = try parseJSON(afterStatusRes.output)
            #expect(afterJSON["authenticated"] as? Bool == false)
            #expect(afterJSON["status"] as? String == "not_logged_in")
            #expect(afterJSON["probe"] as? String == "skipped")
            #expect(XYZAXIMockURLProtocol.recordedRequests().isEmpty)

            // Idempotent repeat logout.
            let repeatLogout = await CLI.runAsync(["auth", "logout", "--format", "json"], dependencies: deps)
            #expect(repeatLogout.exitCode == 0)
            let repeatJSON = try parseJSON(repeatLogout.output)
            #expect(repeatJSON["had_session"] as? Bool == false)
            #expect(repeatJSON["revocation"] as? String == "local_only")
        }
    }

    @Test("QR failure modes (mismatch, expired, used-without-tokens, 429, challenge, declined replacement) leave stored credentials intact")
    func qrFailureModesPreserveStoredCredentials() async throws {
        try await withTempDir { dir in
            let secItem = FakeSecItemClient()
            let coordinator = KeychainSessionCoordinator(operations: secItem, coordinationDirectory: dir)
            let existing = StoredCredentials(
                accessToken: "PRIOR_ACCESS",
                refreshToken: "PRIOR_REFRESH",
                deviceId: "PRIOR-DEV",
                savedAt: "2026-12-08T00:00:00Z"
            )
            try coordinator.save(existing)

            struct CaseSpec {
                let name: String
                let expectedCode: String
                let confirmReplace: Bool
                let handler: @Sendable (RecordedRequest) -> MockProtocolResult
            }

            let cases: [CaseSpec] = [
                CaseSpec(name: "uid_mismatch", expectedCode: "AUTH_IDENTITY_MISMATCH", confirmReplace: true) { req in
                    switch req.url.path {
                    case "/v1/auth/qrcode/create":
                        return .response(status: 200, headers: [:], body: jsonData(["id": "s-1", "url": "https://h5.xiaoyuzhoufm.com/oauth?qrcode_id=s-1"]))
                    case "/v1/auth/qrcode/login":
                        return .response(status: 200, headers: ["x-jike-access-token": "NEW_A", "x-jike-refresh-token": "NEW_R"], body: jsonData(["status": "CONFIRMED"]))
                    case "/web/user/get-me":
                        return .response(status: 200, headers: [:], body: jsonData(["data": ["uid": "UID_WEB"]]))
                    default:
                        return .response(status: 200, headers: [:], body: jsonData(["data": ["uid": "UID_APP"]]))
                    }
                },
                CaseSpec(name: "server_cancelled", expectedCode: "AUTH_CANCELLED", confirmReplace: true) { req in
                    if req.url.path == "/v1/auth/qrcode/create" {
                        return .response(status: 200, headers: [:], body: jsonData(["id": "s-cancel", "url": "https://h5.xiaoyuzhoufm.com/oauth?qrcode_id=s-cancel"]))
                    }
                    return .response(status: 200, headers: [:], body: jsonData(["status": "CANCELLED"]))
                },
                CaseSpec(name: "used_without_tokens", expectedCode: "AUTH_QR_USED", confirmReplace: true) { req in
                    if req.url.path == "/v1/auth/qrcode/create" {
                        return .response(status: 200, headers: [:], body: jsonData(["id": "s-2", "url": "https://h5.xiaoyuzhoufm.com/oauth?qrcode_id=s-2"]))
                    }
                    return .response(status: 200, headers: [:], body: jsonData(["status": "USED"]))
                },
                CaseSpec(name: "http_401_expired", expectedCode: "AUTH_EXPIRED", confirmReplace: true) { req in
                    if req.url.path == "/v1/auth/qrcode/create" {
                        return .response(status: 200, headers: [:], body: jsonData(["id": "s-3", "url": "https://h5.xiaoyuzhoufm.com/oauth?qrcode_id=s-3"]))
                    }
                    return .response(status: 401, headers: [:], body: jsonData(["code": 401]))
                },
                CaseSpec(name: "rate_limited_429", expectedCode: "AUTH_RATE_LIMITED", confirmReplace: true) { req in
                    if req.url.path == "/v1/auth/qrcode/create" {
                        return .response(status: 200, headers: [:], body: jsonData(["id": "s-4", "url": "https://h5.xiaoyuzhoufm.com/oauth?qrcode_id=s-4"]))
                    }
                    return .response(status: 429, headers: [:], body: jsonData(["code": 429]))
                },
                CaseSpec(name: "challenge_slider", expectedCode: "AUTH_CHALLENGE", confirmReplace: true) { req in
                    if req.url.path == "/v1/auth/qrcode/create" {
                        return .response(status: 200, headers: [:], body: jsonData(["id": "s-5", "url": "https://h5.xiaoyuzhoufm.com/oauth?qrcode_id=s-5"]))
                    }
                    return .response(status: 400, headers: [:], body: jsonData(["code": 1003, "message": "slider required"]))
                },
                CaseSpec(name: "replacement_declined", expectedCode: "AUTH_REPLACEMENT_DECLINED", confirmReplace: false) { req in
                    switch req.url.path {
                    case "/v1/auth/qrcode/create":
                        return .response(status: 200, headers: [:], body: jsonData(["id": "s-6", "url": "https://h5.xiaoyuzhoufm.com/oauth?qrcode_id=s-6"]))
                    case "/v1/auth/qrcode/login":
                        return .response(status: 200, headers: ["x-jike-access-token": "NEW_A", "x-jike-refresh-token": "NEW_R"], body: jsonData(["status": "CONFIRMED"]))
                    case "/web/user/get-me", "/v1/profile/get":
                        return .response(status: 200, headers: [:], body: jsonData(["data": ["uid": "UID_SAME"]]))
                    default:
                        return .response(status: 404, headers: [:], body: Data())
                    }
                },
            ]

            let transport = XYZAXIURLSessionTransport(protocolClasses: [XYZAXIMockURLProtocol.self])
            for testCase in cases {
                let clock = AXIVirtualClock()
                XYZAXIMockURLProtocol.reset(handler: testCase.handler)
                let io = StubTerminalIO(hasPrivateTerminal: true, visibleLines: [testCase.confirmReplace ? "y" : "n"])
                let deps = AuthServiceDependencies(
                    io: io,
                    transport: transport,
                    keychainOperations: secItem,
                    coordinationDirectory: dir,
                    environment: [:],
                    clock: { Date(timeIntervalSince1970: 1_765_000_000) },
                    monotonicNow: { clock.now },
                    monotonicSleep: { clock.advance(to: $0) }
                )
                let res = await CLI.runAsync(["auth", "login", "--format", "json"], dependencies: deps)
                #expect(res.exitCode == 1, "Expected failure for \(testCase.name)")
                let json = try parseJSON(res.output)
                #expect(json["code"] as? String == testCase.expectedCode, "Mismatch for \(testCase.name)")
                #expect(try coordinator.load() == existing, "Existing session mutated on \(testCase.name)")
            }
        }
    }

    @Test("401 triggers single refresh without sending expired access token, and terminal auth errors short-circuit subsequent requests")
    func singleRefreshAndTerminalErrorCircuitBreaker() async throws {
        try await withTempDir { dir in
            let secItem = FakeSecItemClient()
            let coordinator = KeychainSessionCoordinator(operations: secItem, coordinationDirectory: dir)
            let initial = StoredCredentials(
                accessToken: "EXPIRED_ACCESS_1",
                refreshToken: "VALID_REFRESH_1",
                deviceId: "DEV-CB-1",
                savedAt: "2026-12-08T00:00:00Z"
            )
            try coordinator.save(initial)

            let transport = XYZAXIURLSessionTransport(protocolClasses: [XYZAXIMockURLProtocol.self])

            // 1. 401 -> single refresh (no expired access token sent) -> retry succeeds -> Keychain updated.
            final class Counter: @unchecked Sendable {
                private let lock = NSLock()
                private var value = 0
                func next() -> Int { lock.withLock { value += 1; return value } }
            }
            let profileCalls = Counter()
            XYZAXIMockURLProtocol.reset { req in
                if req.url.path == "/app_auth_tokens.refresh" {
                    #expect(req.headers["x-jike-refresh-token"] == "VALID_REFRESH_1")
                    #expect(req.headers["x-jike-access-token"] == nil)
                    return .response(
                        status: 200,
                        headers: [
                            "x-jike-access-token": "FRESH_ACCESS_2",
                            "x-jike-refresh-token": "FRESH_REFRESH_2",
                        ],
                        body: jsonData(["success": true])
                    )
                }
                let call = profileCalls.next()
                if call == 1 {
                    #expect(req.headers["x-jike-access-token"] == "EXPIRED_ACCESS_1")
                    return .response(status: 401, headers: [:], body: jsonData(["code": 401]))
                }
                #expect(req.headers["x-jike-access-token"] == "FRESH_ACCESS_2")
                return .response(status: 200, headers: [:], body: jsonData(["data": ["uid": "UID_REFRESHED"]]))
            }

            let deps = AuthServiceDependencies(
                io: StubTerminalIO(hasPrivateTerminal: false),
                transport: transport,
                keychainOperations: secItem,
                coordinationDirectory: dir,
                environment: [:],
                clock: { Date(timeIntervalSince1970: 1_765_000_000) }
            )
            let refreshedRes = await CLI.runAsync(["auth", "status", "--format", "json"], dependencies: deps)
            #expect(refreshedRes.exitCode == 0)
            let refreshedJSON = try parseJSON(refreshedRes.output)
            #expect(refreshedJSON["refreshed"] as? Bool == true)
            #expect(refreshedJSON["probe"] as? String == "ok")
            let snapAfter = try coordinator.sessionSnapshot()
            #expect(snapAfter.generation == 2)
            #expect(snapAfter.credentials?.accessToken == "FRESH_ACCESS_2")

            // 2. Indeterminate errors emit authenticated: null (not false), while confirmed rejections emit false.
            let indeterminateCases: [(String, MockProtocolResult)] = [
                ("rate_limited_429", .response(status: 429, headers: ["Retry-After": "30"], body: jsonData(["code": 429]))),
                ("server_502", .response(status: 502, headers: [:], body: Data())),
                ("transport_error", .error(NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut))),
                ("invalid_shape", .response(status: 200, headers: [:], body: Data("not-json".utf8))),
            ]
            for (name, reply) in indeterminateCases {
                XYZAXIMockURLProtocol.reset { _ in reply }
                let res = await CLI.runAsync(["auth", "status", "--format", "json"], dependencies: deps)
                #expect(res.exitCode == 1, "Expected exit 1 for \(name)")
                let json = try parseJSON(res.output)
                #expect(json["authenticated"] is NSNull, "Expected authenticated: null for \(name), got \(json["authenticated"] ?? "nil")")
                #expect(XYZAXIMockURLProtocol.recordedRequests().map(\.url.path) == ["/v1/profile/get"])
                #expect(try coordinator.sessionSnapshot().credentials?.accessToken == "FRESH_ACCESS_2")
            }

            secItem.forcedReadStatus = errSecIO
            let kcErrRes = await CLI.runAsync(["auth", "status", "--format", "json"], dependencies: deps)
            #expect(kcErrRes.exitCode == 1)
            let kcErrJSON = try parseJSON(kcErrRes.output)
            #expect(kcErrJSON["authenticated"] is NSNull)
            #expect(kcErrJSON["code"] as? String == "CREDENTIAL_UNREADABLE")
            secItem.forcedReadStatus = nil

            XYZAXIMockURLProtocol.reset { _ in .response(status: 403, headers: [:], body: jsonData(["code": 403])) }
            let forbiddenStatus = await CLI.runAsync(["auth", "status", "--format", "json"], dependencies: deps)
            #expect(forbiddenStatus.exitCode == 1)
            #expect(try parseJSON(forbiddenStatus.output)["authenticated"] as? Bool == false)

            // 3. Terminal auth error (403 / challenge / double-401) and every post-claim refresh failure latch the circuit breaker.
            let cbModes = ["forbidden", "challenge", "double401", "refresh_502", "refresh_429", "refresh_transport", "refresh_save_fail"]
            for mode in cbModes {
                let subDir = dir.appendingPathComponent("cb-\(mode)", isDirectory: true)
                let subSec = FakeSecItemClient()
                let subCoord = KeychainSessionCoordinator(operations: subSec, coordinationDirectory: subDir)
                try subCoord.save(initial)
                let sharedClient = XYZAXIAccountClient(transport: transport, coordinator: subCoord)

                XYZAXIMockURLProtocol.reset { req in
                    if mode == "forbidden" {
                        return .response(status: 403, headers: [:], body: jsonData(["code": 403]))
                    }
                    if mode == "challenge" {
                        return .response(status: 400, headers: [:], body: jsonData(["code": 1003, "message": "captcha"]))
                    }
                    if req.url.path == "/app_auth_tokens.refresh" {
                        switch mode {
                        case "refresh_502":
                            return .response(status: 502, headers: [:], body: Data())
                        case "refresh_429":
                            return .response(status: 429, headers: [:], body: jsonData(["code": 429]))
                        case "refresh_transport":
                            return .error(NSError(domain: NSURLErrorDomain, code: NSURLErrorNetworkConnectionLost))
                        default:
                            if mode == "refresh_save_fail" {
                                subSec.forcedSaveStatus = errSecIO
                            }
                            return .response(status: 200, headers: ["x-jike-access-token": "STILL_BAD_A", "x-jike-refresh-token": "STILL_BAD_R"], body: jsonData(["success": true]))
                        }
                    }
                    return .response(status: 401, headers: [:], body: jsonData(["code": 401]))
                }

                do {
                    _ = try await sharedClient.probeProfile()
                    Issue.record("Expected first probe to fail for \(mode)")
                } catch {}
                subSec.forcedSaveStatus = nil
                let expectedFirstCalls = switch mode {
                case "forbidden", "challenge": 1
                case "double401": 3
                default: 2
                }
                let countAfterFirst = XYZAXIMockURLProtocol.recordedRequests().count
                #expect(countAfterFirst == expectedFirstCalls, "Unexpected call count for \(mode)")

                // Second request MUST short-circuit immediately with ZERO outbound HTTP requests.
                do {
                    _ = try await sharedClient.probeProfile()
                    Issue.record("Expected second probe to short-circuit for \(mode)")
                } catch {}
                #expect(XYZAXIMockURLProtocol.recordedRequests().count == countAfterFirst, "Circuit breaker failed to stop outbound request for \(mode)")
                #expect(await sharedClient.latchedTerminalError != nil, "Expected latchedTerminalError for \(mode)")
            }
        }
    }
}
