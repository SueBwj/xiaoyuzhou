import Foundation
import Testing
@testable import XiaoyuzhouExporterCore
@testable import XYZAXICore

private final class CDNMockState: @unchecked Sendable {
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

private final class TranscriptCDNMockURLProtocol: URLProtocol, @unchecked Sendable {
    private static let state = CDNMockState()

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
            bodyData: request.httpBody
        )
        guard let handler = Self.state.record(recorded) else {
            client?.urlProtocol(self, didFailWithError: NSError(domain: "TranscriptCDNMockURLProtocol", code: -1))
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
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: URL(string: location)!), redirectResponse: http)
            client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
        case .error(let err):
            client?.urlProtocol(self, didFailWithError: err)
        }
    }

    override func stopLoading() {}
}

private final class StubAXITransport: XYZAXITransport, @unchecked Sendable {
    struct Call: Sendable {
        let operation: XYZAXIOperation
        let queryItems: [URLQueryItem]
        let headers: [String: String]
        let body: Data?

        var bodyJSON: [String: Any]? {
            guard let body, !body.isEmpty else { return nil }
            return try? JSONSerialization.jsonObject(with: body) as? [String: Any]
        }
    }

    private let lock = NSLock()
    private let handler: @Sendable (Call) throws -> HTTPResponseData
    private var recordedCalls: [Call] = []

    init(handler: @escaping @Sendable (Call) throws -> HTTPResponseData) {
        self.handler = handler
    }

    func send(
        operation: XYZAXIOperation,
        headers: [String: String],
        body: Data?
    ) async throws -> HTTPResponseData {
        try await send(operation: operation, queryItems: [], headers: headers, body: body)
    }

    func send(
        operation: XYZAXIOperation,
        queryItems: [URLQueryItem],
        headers: [String: String],
        body: Data?
    ) async throws -> HTTPResponseData {
        let call = Call(operation: operation, queryItems: queryItems, headers: headers, body: body)
        lock.withLock {
            recordedCalls.append(call)
        }
        return try handler(call)
    }

    var calls: [Call] {
        lock.withLock { recordedCalls }
    }
}

private final class StubNonTTYTerminalIO: TerminalIO, @unchecked Sendable {
    let hasPrivateTerminal: Bool = false
    func writeStdout(_ text: String) {}
    func writeStderr(_ text: String) {}
    func readVisibleLine(prompt: String) -> String? { nil }
    func readHiddenLine(prompt: String) -> String? { nil }
}

private func encodeJSON(_ object: Any) -> Data {
    try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
}

private func jsonObject(from output: String) throws -> [String: Any] {
    try #require(JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any])
}

private func makeDependencies(
    keychain: FakeSecItemClient,
    coordinationDir: URL,
    transport: XYZAXITransport,
    cdnTransport: TranscriptCDNTransport = XYZAXITranscriptCDNClient(
        protocolClasses: [TranscriptCDNMockURLProtocol.self]
    ),
    service: String = "com.suebwj.xiaoyuzhou.axi.test"
) -> AuthServiceDependencies {
    AuthServiceDependencies(
        io: StubNonTTYTerminalIO(),
        transport: transport,
        transcriptCDNTransport: cdnTransport,
        keychainOperations: keychain,
        coordinationDirectory: coordinationDir,
        environment: ["XYZ_AXI_KEYCHAIN_SERVICE": service]
    )
}

private func seedCredentials(
    in keychain: FakeSecItemClient,
    coordinationDir: URL,
    service: String = "com.suebwj.xiaoyuzhou.axi.test",
    accessToken: String = "acc-token-1",
    refreshToken: String = "ref-token-1",
    deviceID: String = "dev-id-1"
) throws {
    let coordinator = KeychainSessionCoordinator(
        service: service,
        account: KeychainConfiguration.defaultAccount,
        operations: keychain,
        coordinationDirectory: coordinationDir
    )
    try coordinator.save(
        StoredCredentials(
            accessToken: accessToken,
            refreshToken: refreshToken,
            deviceId: deviceID,
            savedAt: "2026-12-09T00:00:00Z"
        )
    )
}

@Suite("XIAO-60 episode, comments, and remote transcript", .serialized)
struct EpisodeAndRemoteTranscriptTests {
    @Test func networkPolicyValidatesEpisodeQueryAndRejectsUnexpectedQueries() throws {
        let validEpisodeURL = URL(string: "https://api.xiaoyuzhoufm.com/v1/episode/get?eid=662b664a8a089719b7f6bbd3")!
        var validReq = URLRequest(url: validEpisodeURL)
        validReq.httpMethod = "GET"
        try XYZAXINetworkPolicy.validate(request: validReq, operation: .episodeGet)
        #expect(try XYZAXINetworkPolicy.resolveOperation(url: validEpisodeURL, method: "GET") == .episodeGet)

        for badURL in [
            "https://api.xiaoyuzhoufm.com/v1/episode/get",
            "https://api.xiaoyuzhoufm.com/v1/episode/get?eid=ep1&extra=1",
            "https://api.xiaoyuzhoufm.com/v1/episode/get?eid=../bad",
            "https://api.xiaoyuzhoufm.com/v1/episode/get?eid=ep1#frag",
        ] {
            var req = URLRequest(url: URL(string: badURL)!)
            req.httpMethod = "GET"
            #expect(throws: ExporterError.self) {
                try XYZAXINetworkPolicy.validate(request: req, operation: .episodeGet)
            }
        }

        var commentReq = URLRequest(url: URL(string: "https://api.xiaoyuzhoufm.com/v1/comment/list-primary?eid=ep1")!)
        commentReq.httpMethod = "POST"
        #expect(throws: ExporterError.self) {
            try XYZAXINetworkPolicy.validate(request: commentReq, operation: .commentPrimaryList)
        }
    }

    @Test func episodeViewTruncatesAt1000CharsRefreshesOn401AndSupportsFull() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let keychain = FakeSecItemClient()
        try seedCredentials(in: keychain, coordinationDir: tempDir)

        let longNotes = "<p>" + String(repeating: "文", count: 1050) + "</p>"
        let transport = StubAXITransport { call in
            switch call.operation {
            case .episodeGet:
                #expect(call.queryItems == [URLQueryItem(name: "eid", value: "ep-100")])
                if call.headers["x-jike-access-token"] == "acc-token-1" {
                    return HTTPResponseData(statusCode: 401, headers: [:], body: Data())
                }
                #expect(call.headers["x-jike-access-token"] == "acc-token-2")
                return HTTPResponseData(
                    statusCode: 200,
                    headers: [:],
                    body: encodeJSON([
                        "code": 200,
                        "data": [
                            "eid": "ep-100",
                            "title": "\u{1B}[31m测试单集\u{1B}[0m",
                            "description": "简短描述",
                            "shownotes": longNotes,
                            "duration": 1820,
                            "pubDate": "2026-12-08T08:00:00.000Z",
                            "podcast": ["pid": "pod-100", "title": "测试播客"],
                            "transcriptMediaId": "tm-100",
                        ],
                    ])
                )
            case .refreshToken:
                return HTTPResponseData(
                    statusCode: 200,
                    headers: [
                        "x-jike-access-token": "acc-token-2",
                        "x-jike-refresh-token": "ref-token-2",
                    ],
                    body: encodeJSON(["success": true])
                )
            default:
                Issue.record("Unexpected operation \(call.operation.rawValue)")
                return HTTPResponseData(statusCode: 500, headers: [:], body: Data())
            }
        }

        let deps = makeDependencies(keychain: keychain, coordinationDir: tempDir, transport: transport)
        let previewResult = await CLI.runAsync(["episode", "view", "ep-100", "--format", "json"], dependencies: deps)
        #expect(previewResult.exitCode == 0)
        let preview = try jsonObject(from: previewResult.output)
        #expect(preview["eid"] as? String == "ep-100")
        #expect(preview["title"] as? String == "测试单集")
        #expect(preview["podcast_title"] as? String == "测试播客")
        #expect(preview["duration_seconds"] as? Int == 1820)
        #expect(preview["shownotes_characters"] as? Int == 1050)
        #expect((preview["shownotes"] as? String)?.count == 1000)
        #expect(preview["shownotes_truncated"] as? Bool == true)
        #expect(preview["truncated"] as? Bool == true)
        let help = try #require(preview["help"] as? [String])
        #expect(help.contains { $0.contains("xyz-axi episode view ep-100 --full") })
        #expect(!previewResult.output.contains("acc-token-2"))
        #expect(!previewResult.output.contains("ref-token-2"))

        let fullResult = await CLI.runAsync(["episode", "view", "ep-100", "--full"], dependencies: deps)
        #expect(fullResult.exitCode == 0)
        #expect(fullResult.output.contains("shownotes_truncated: false"))
        #expect(fullResult.output.contains("shownotes_characters: 1050"))
    }

    @Test func episodeCommentsPaginatesSanitizesAndDistinguishesZeroVsUnknown() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let keychain = FakeSecItemClient()
        try seedCredentials(in: keychain, coordinationDir: tempDir)

        let transport = StubAXITransport { call in
            #expect(call.operation == .commentPrimaryList)
            let body = try #require(call.bodyJSON)
            let owner = try #require(body["owner"] as? [String: Any])
            #expect(owner["id"] as? String == "ep-comments-1")
            #expect(owner["type"] as? String == "EPISODE")
            if body["loadMoreKey"] == nil {
                return HTTPResponseData(
                    statusCode: 200,
                    headers: [:],
                    body: encodeJSON([
                        "code": 200,
                        "data": [
                            "data": [
                                [
                                    "id": "c-1",
                                    "text": "\u{1B}[32m第一条主评论\u{1B}[0m",
                                    "likeCount": 0,
                                    "threadReplyCount": 2,
                                    "pinned": true,
                                    "createdAt": "2026-12-08T10:00:00Z",
                                    "author": ["nickname": "听友A\u{0007}"],
                                ],
                            ],
                            "loadMoreKey": [
                                "direction": "NEXT",
                                "hotSortScore": 0.9,
                                "id": "c-1",
                            ],
                            "totalCount": 2,
                        ],
                    ])
                )
            }
            let cursorObj = try #require(body["loadMoreKey"] as? [String: Any])
            #expect(cursorObj["id"] as? String == "c-1")
            return HTTPResponseData(
                statusCode: 200,
                headers: [:],
                body: encodeJSON([
                    "code": 200,
                    "data": [
                        [
                            "id": "c-2",
                            "text": "第二页评论",
                            "createdAt": "2026-12-08T09:00:00Z",
                            "author": ["nickname": "听友B"],
                        ],
                    ],
                    "loadMoreKey": NSNull(),
                ])
            )
        }

        let deps = makeDependencies(keychain: keychain, coordinationDir: tempDir, transport: transport)
        let page1Res = await CLI.runAsync(
            ["episode", "comments", "ep-comments-1", "--limit", "5", "--order", "time", "--format", "json"],
            dependencies: deps
        )
        #expect(page1Res.exitCode == 0)
        let page1 = try jsonObject(from: page1Res.output)
        #expect(page1["returned"] as? Int == 1)
        #expect(page1["total_count"] as? Int == 2)
        #expect(page1["has_more"] as? Bool == true)
        let cursor = try #require(page1["next_cursor"] as? String)
        let page1Help = try #require(page1["help"] as? [String])
        #expect(page1Help.contains { $0.contains("--order time --cursor <next_cursor>") })
        let page1Rows = try #require(page1["comments"] as? [[String: Any]])
        #expect(page1Rows[0]["text"] as? String == "第一条主评论")
        #expect(page1Rows[0]["author_nickname"] as? String == "听友A")
        #expect(page1Rows[0]["like_count"] as? Int == 0)
        #expect(page1Rows[0]["pinned"] == nil)

        let page2Res = await CLI.runAsync(
            ["episode", "comments", "ep-comments-1", "--cursor", cursor, "--fields", "id,text,like_count,pinned", "--format", "json"],
            dependencies: deps
        )
        #expect(page2Res.exitCode == 0)
        let page2 = try jsonObject(from: page2Res.output)
        #expect(page2["has_more"] as? Bool == false)
        #expect(page2["next_cursor"] is NSNull)
        #expect(page2["total_count"] is NSNull)
        let page2Rows = try #require(page2["comments"] as? [[String: Any]])
        #expect(page2Rows[0]["id"] as? String == "c-2")
        #expect(page2Rows[0]["like_count"] is NSNull)
        #expect(page2Rows[0]["pinned"] is NSNull)

        let badCursor = await CLI.runAsync(["episode", "comments", "ep-comments-1", "--cursor", "not-valid-base64!"], dependencies: deps)
        #expect(badCursor.exitCode == 2)
        #expect(badCursor.output.contains("VALIDATION_ERROR"))
    }

    @Test func episodeCommentsDetectsCursorLoopAndAllowsEmptyComments() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let keychain = FakeSecItemClient()
        try seedCredentials(in: keychain, coordinationDir: tempDir)

        let loopTransport = StubAXITransport { _ in
            HTTPResponseData(
                statusCode: 200,
                headers: [:],
                body: encodeJSON([
                    "code": 200,
                    "data": [],
                    "loadMoreKey": ["id": "same-cursor"],
                    "totalCount": 0,
                ])
            )
        }
        let deps = makeDependencies(keychain: keychain, coordinationDir: tempDir, transport: loopTransport)
        let first = await CLI.runAsync(["episode", "comments", "ep-empty", "--format", "json"], dependencies: deps)
        #expect(first.exitCode == 0)
        let firstObj = try jsonObject(from: first.output)
        #expect(firstObj["total_count"] as? Int == 0)
        #expect(firstObj["returned"] as? Int == 0)
        let cursor = try #require(firstObj["next_cursor"] as? String)

        let second = await CLI.runAsync(["episode", "comments", "ep-empty", "--cursor", cursor, "--format", "json"], dependencies: deps)
        #expect(second.exitCode == 1)
        #expect(second.output.contains("CURSOR_ANOMALY"))
    }

    @Test func remoteTranscriptDownloadsWithUncredentialedHardenedClientAndSupportsViewSearchExport() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let keychain = FakeSecItemClient()
        try seedCredentials(in: keychain, coordinationDir: tempDir)

        let signedURL = "https://cdn.example.invalid/transcripts/ep-tr-1.json?Expires=1890000000&Signature=secret-sig"
        TranscriptCDNMockURLProtocol.reset { _ in
            .response(
                status: 200,
                headers: ["Content-Type": "application/json"],
                body: encodeJSON([
                    ["startMs": 2000, "text": "Second line\u{1B}[31m clean\u{1B}[0m"],
                    ["startMs": 0, "text": "Opening line " + String(repeating: "x", count: 1005)],
                ])
            )
        }

        let transport = StubAXITransport { call in
            switch call.operation {
            case .episodeGet:
                return HTTPResponseData(
                    statusCode: 200,
                    headers: [:],
                    body: encodeJSON([
                        "code": 200,
                        "data": [
                            "eid": "ep-tr-1",
                            "transcriptMediaId": "native-tm-1",
                            "media": ["id": "fallback-media-id"],
                        ],
                    ])
                )
            case .episodeTranscriptGet:
                let body = try #require(call.bodyJSON)
                #expect(body["eid"] as? String == "ep-tr-1")
                #expect(body["mediaId"] as? String == "native-tm-1")
                return HTTPResponseData(
                    statusCode: 200,
                    headers: [:],
                    body: encodeJSON([
                        "code": 200,
                        "data": ["transcriptUrl": signedURL],
                    ])
                )
            default:
                Issue.record("Unexpected operation \(call.operation.rawValue)")
                return HTTPResponseData(statusCode: 500, headers: [:], body: Data())
            }
        }

        let cdnClient = XYZAXITranscriptCDNClient(protocolClasses: [TranscriptCDNMockURLProtocol.self])
        #expect(cdnClient.configuration.connectionProxyDictionary as? [String: Any] != nil)
        #expect((cdnClient.configuration.connectionProxyDictionary ?? [:]).isEmpty)
        #expect(cdnClient.configuration.httpCookieStorage == nil)
        #expect(cdnClient.configuration.httpShouldSetCookies == false)
        #expect(cdnClient.configuration.urlCache == nil)
        #expect(cdnClient.configuration.urlCredentialStorage == nil)

        let deps = makeDependencies(
            keychain: keychain,
            coordinationDir: tempDir,
            transport: transport,
            cdnTransport: cdnClient
        )

        let viewRes = await CLI.runAsync(["transcript", "view", "--eid", "ep-tr-1", "--format", "json"], dependencies: deps)
        #expect(viewRes.exitCode == 0)
        let viewObj = try jsonObject(from: viewRes.output)
        #expect(viewObj["source"] as? String == "remote_transcript")
        #expect(viewObj["eid"] as? String == "ep-tr-1")
        #expect(viewObj["media_id"] as? String == "native-tm-1")
        #expect(viewObj["truncated"] as? Bool == true)
        #expect(!viewRes.output.contains("secret-sig"))
        #expect(!viewRes.output.contains("cdn.example.invalid"))

        let cdnRequests = TranscriptCDNMockURLProtocol.recordedRequests()
        #expect(cdnRequests.count == 1)
        let loweredHeaders = Dictionary(uniqueKeysWithValues: cdnRequests[0].headers.map { ($0.key.lowercased(), $0.value) })
        let expectedForbiddenHeaders = [
            "x-jike-access-token",
            "x-jike-refresh-token",
            "x-jike-device-id",
            "x-jike-device-properties",
            "authorization",
            "cookie",
            "local-time",
        ]
        for forbidden in expectedForbiddenHeaders {
            #expect(loweredHeaders[forbidden] == nil)
        }
        #expect(Set(loweredHeaders.keys) == ["accept", "user-agent"])

        let searchRes = await CLI.runAsync(["transcript", "search", "clean", "--eid", "ep-tr-1", "--context", "1", "--format", "json"], dependencies: deps)
        #expect(searchRes.exitCode == 0)
        let searchObj = try jsonObject(from: searchRes.output)
        #expect(searchObj["matches"] as? Int == 1)
        #expect(searchObj["returned"] as? Int == 2)

        let exportURL = tempDir.appendingPathComponent("remote.md")
        let exportRes = await CLI.runAsync(
            ["transcript", "export", "--eid", "ep-tr-1", "--output", exportURL.path, "--format", "json"],
            dependencies: deps
        )
        #expect(exportRes.exitCode == 0)
        let exported = try String(contentsOf: exportURL, encoding: .utf8)
        #expect(exported.contains("[2000 ms] Second line clean"))
    }

    @Test func remoteTranscriptDistinguishesMissingTranscriptMediaIDFromNoTranscript() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let keychain = FakeSecItemClient()
        try seedCredentials(in: keychain, coordinationDir: tempDir)

        let missingMediaTransport = StubAXITransport { call in
            #expect(call.operation == .episodeGet)
            return HTTPResponseData(
                statusCode: 200,
                headers: [:],
                body: encodeJSON(["code": 200, "data": ["eid": "ep-no-media", "title": "无媒体ID"]])
            )
        }
        let missingMediaRes = await CLI.runAsync(
            ["transcript", "view", "--eid", "ep-no-media", "--format", "json"],
            dependencies: makeDependencies(keychain: keychain, coordinationDir: tempDir, transport: missingMediaTransport)
        )
        #expect(missingMediaRes.exitCode == 1)
        #expect(try jsonObject(from: missingMediaRes.output)["code"] as? String == "TRANSCRIPT_MEDIA_ID_MISSING")
        #expect(missingMediaTransport.calls.count == 1)

        let noTranscriptTransport = StubAXITransport { call in
            switch call.operation {
            case .episodeGet:
                return HTTPResponseData(
                    statusCode: 200,
                    headers: [:],
                    body: encodeJSON([
                        "code": 200,
                        "data": ["eid": "ep-no-tr", "transcriptMediaId": "tm-2"],
                    ])
                )
            case .episodeTranscriptGet:
                return HTTPResponseData(
                    statusCode: 200,
                    headers: [:],
                    body: encodeJSON(["code": 200, "data": ["transcriptUrl": NSNull()]])
                )
            default:
                return HTTPResponseData(statusCode: 500, headers: [:], body: Data())
            }
        }
        let noTranscriptRes = await CLI.runAsync(
            ["transcript", "view", "--eid", "ep-no-tr", "--format", "json"],
            dependencies: makeDependencies(keychain: keychain, coordinationDir: tempDir, transport: noTranscriptTransport)
        )
        #expect(noTranscriptRes.exitCode == 1)
        #expect(try jsonObject(from: noTranscriptRes.output)["code"] as? String == "TRANSCRIPT_NOT_AVAILABLE")
    }

    @Test func cdnClientEnforces10MiBCeilingBlocksRedirectsAndRejectsUnsafeURLs() async throws {
        let cdnClient = XYZAXITranscriptCDNClient(
            maxBytes: 1024,
            protocolClasses: [TranscriptCDNMockURLProtocol.self]
        )

        for unsafeURL in [
            "http://cdn.example.invalid/t.json",
            "https://user:pass@cdn.example.invalid/t.json",
            "https://cdn.example.invalid:8443/t.json",
            "https://127.0.0.1/t.json",
            "https://127.1/t.json",
            "https://0177.0.0.1/t.json",
            "https://0x7f000001/t.json",
            "https://100.64.0.1/t.json",
            "https://localhost/t.json",
            "https://localhost./t.json",
            "https://sub.localhost/t.json",
            "https://printer.local/t.json",
            "https://[::1]/t.json",
            "https://[::ffff:127.0.0.1]/t.json",
            "https://[fe80::1]/t.json",
            "https://[fd00::1]/t.json",
            "https://169.254.169.254/latest/meta-data",
        ] {
            await #expect(throws: ExporterError.self) {
                _ = try await cdnClient.fetchTranscript(from: URL(string: unsafeURL)!)
            }
        }

        TranscriptCDNMockURLProtocol.reset { _ in
            .redirect(status: 302, location: "https://evil.example.invalid/steal")
        }
        await #expect(throws: ExporterError.redirectRejected(operation: "episode_transcript.cdn_download", status: 302)) {
            _ = try await cdnClient.fetchTranscript(from: URL(string: "https://cdn.example.invalid/redirect")!)
        }

        TranscriptCDNMockURLProtocol.reset { _ in
            .response(
                status: 200,
                headers: ["Content-Type": "application/json"],
                body: Data(repeating: 65, count: 1025)
            )
        }
        await #expect(throws: TranscriptCDNError.payloadTooLarge(limitBytes: 1024)) {
            _ = try await cdnClient.fetchTranscript(from: URL(string: "https://cdn.example.invalid/oversized")!)
        }

        #expect(XYZAXITranscriptCDNClient.maxTranscriptBytes == 10 * 1024 * 1024)
    }

    @Test func transcriptCLIRejectsMutuallyExclusiveInputAndEid() async throws {
        let both = await CLI.runAsync(["transcript", "view", "--input", "a.json", "--eid", "ep-1", "--format", "json"])
        #expect(both.exitCode == 2)
        #expect(try jsonObject(from: both.output)["code"] as? String == "VALIDATION_ERROR")

        let neither = await CLI.runAsync(["transcript", "view", "--format", "json"])
        #expect(neither.exitCode == 2)
        #expect(try jsonObject(from: neither.output)["code"] as? String == "VALIDATION_ERROR")

        let badEID = await CLI.runAsync(["transcript", "view", "--eid", "bad/id", "--format", "json"])
        #expect(badEID.exitCode == 2)
        #expect(try jsonObject(from: badEID.output)["code"] as? String == "VALIDATION_ERROR")
    }
}
