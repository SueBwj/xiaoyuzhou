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

    @Test("Allowlist permits only pinned auth/profile endpoints and transport blocks proxies, cookies, and redirects")
    func networkPolicyAndTransportHardening() async throws {
        for op in XYZAXIOperation.allCases {
            var req = URLRequest(url: op.url)
            req.httpMethod = op.method
            try XYZAXINetworkPolicy.validate(request: req, operation: op)
            #expect(try XYZAXINetworkPolicy.resolveOperation(url: op.url, method: op.method) == op)
        }

        let forbidden: [(String, String)] = [
            ("https://api.xiaoyuzhoufm.com/v1/playlist/patch", "POST"),
            ("https://api.xiaoyuzhoufm.com/v1/playback-progress/update", "POST"),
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
        ]
        let detector = try #require(CIDetector(ofType: CIDetectorTypeQRCode, context: nil, options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]))

        for payload in payloads {
            let matrix = try TerminalQR.encode(Array(payload.utf8))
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

            let badServiceDeps = AuthServiceDependencies(
                io: StubTerminalIO(hasPrivateTerminal: true),
                transport: transport,
                keychainOperations: secItem,
                coordinationDirectory: dir,
                environment: [KeychainConfiguration.serviceEnvVar: "bad service/name"]
            )
            let badServiceRes = await CLI.runAsync(["auth", "status", "--format", "json"], dependencies: badServiceDeps)
            #expect(badServiceRes.exitCode == 2)
            #expect(badServiceRes.output.contains("VALIDATION_ERROR"))
            #expect(!badServiceRes.output.contains("bad service/name"))
            #expect(XYZAXIMockURLProtocol.recordedRequests().isEmpty)
        }
    }

    @Test("QR login saves non-synchronizable isolated Keychain item, cross-verifies identity, and status/logout work cleanly")
    func qrLoginThenStatusThenLogoutRoundTrip() async throws {
        try await withTempDir { dir in
            let secItem = FakeSecItemClient()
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
                keychainOperations: secItem,
                coordinationDirectory: dir,
                environment: [KeychainConfiguration.serviceEnvVar: isolatedService],
                deviceIdGenerator: { "RANDOM-DEVICE-UUID-1" },
                clock: { Date(timeIntervalSince1970: 1_765_000_000) },
                monotonicNow: { clock.now },
                monotonicSleep: { clock.advance(to: $0) }
            )

            let loginRes = await CLI.runAsync(["auth", "login", "--format", "json"], dependencies: deps)
            #expect(loginRes.exitCode == 0)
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

            // Process B: auth status reuses Keychain and executes minimal probe (TOON & JSON equivalent).
            XYZAXIMockURLProtocol.reset { req in
                #expect(req.url.path == "/v1/profile/get")
                #expect(req.headers["x-jike-access-token"] == "QR_SECRET_ACCESS_1")
                return .response(status: 200, headers: [:], body: jsonData(["data": ["uid": "UID_MATCHED_1", "nickname": "PrivateName"]]))
            }
            let statusJSONRes = await CLI.runAsync(["--format", "json", "auth", "status"], dependencies: deps)
            #expect(statusJSONRes.exitCode == 0)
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

            // Process C: auth logout removes only isolated item with revocation: local_only.
            XYZAXIMockURLProtocol.reset { _ in
                Issue.record("Logout must not make network requests")
                return .response(status: 500, headers: [:], body: Data())
            }
            let logoutRes = await CLI.runAsync(["auth", "logout", "--format", "json"], dependencies: deps)
            #expect(logoutRes.exitCode == 0)
            let logoutJSON = try parseJSON(logoutRes.output)
            #expect(logoutJSON["authenticated"] as? Bool == false)
            #expect(logoutJSON["status"] as? String == "logged_out")
            #expect(logoutJSON["had_session"] as? Bool == true)
            #expect(logoutJSON["revocation"] as? String == "local_only")
            #expect(XYZAXIMockURLProtocol.recordedRequests().isEmpty)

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

            // 2. 429 never triggers refresh and preserves credentials.
            XYZAXIMockURLProtocol.reset { _ in
                .response(status: 429, headers: ["Retry-After": "30"], body: jsonData(["code": 429]))
            }
            let rateLimitedRes = await CLI.runAsync(["auth", "status", "--format", "json"], dependencies: deps)
            #expect(rateLimitedRes.exitCode == 1)
            #expect(XYZAXIMockURLProtocol.recordedRequests().map(\.url.path) == ["/v1/profile/get"])
            #expect(try coordinator.sessionSnapshot().credentials?.accessToken == "FRESH_ACCESS_2")

            // 3. Terminal auth error (403 / challenge / double-401) latches circuit breaker on shared client.
            for mode in ["forbidden", "challenge", "double401"] {
                let subDir = dir.appendingPathComponent("cb-\(mode)", isDirectory: true)
                let subCoord = KeychainSessionCoordinator(operations: FakeSecItemClient(), coordinationDirectory: subDir)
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
                        return .response(status: 200, headers: ["x-jike-access-token": "STILL_BAD_A", "x-jike-refresh-token": "STILL_BAD_R"], body: jsonData(["success": true]))
                    }
                    return .response(status: 401, headers: [:], body: jsonData(["code": 401]))
                }

                do {
                    _ = try await sharedClient.probeProfile()
                    Issue.record("Expected first probe to fail for \(mode)")
                } catch {}
                let countAfterFirst = XYZAXIMockURLProtocol.recordedRequests().count
                #expect(countAfterFirst == (mode == "double401" ? 3 : 1))

                // Second request MUST short-circuit immediately with ZERO outbound HTTP requests.
                do {
                    _ = try await sharedClient.probeProfile()
                    Issue.record("Expected second probe to short-circuit for \(mode)")
                } catch let err as ExporterError {
                    #expect(XYZAXIAccountClient.isTerminalAuthError(err))
                }
                #expect(XYZAXIMockURLProtocol.recordedRequests().count == countAfterFirst)
                #expect(await sharedClient.latchedTerminalError != nil)
            }
        }
    }
}
