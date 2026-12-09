import Foundation
import Testing
@testable import XiaoyuzhouExporterCore
@testable import XYZAXICore

private final class IRMockProtocolState: @unchecked Sendable {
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

private final class IRMockURLProtocol: URLProtocol, @unchecked Sendable {
    private static let state = IRMockProtocolState()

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
            client?.urlProtocol(self, didFailWithError: NSError(domain: "IRMockURLProtocol", code: -1))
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

private func parseJSON(_ output: String) throws -> [String: Any] {
    try #require(JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any])
}

private final class CounterBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int { lock.withLock { value += 1; return value } }
}

@Suite("XIAO-59 inbox and recommendations CLI", .serialized)
struct InboxRecommendationsTests {
    private func withDependencies(
        seeded: StoredCredentials? = StoredCredentials(
            accessToken: "INBOX_SECRET_ACCESS_1",
            refreshToken: "INBOX_SECRET_REFRESH_1",
            deviceId: "INBOX-DEVICE-ID-1",
            savedAt: "2026-12-09T00:00:00Z"
        ),
        _ body: (AuthServiceDependencies, KeychainSessionCoordinator, FakeSecItemClient) async throws -> Void
    ) async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("xyz-axi-ir-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }

        let secItem = FakeSecItemClient()
        let service = "com.suebwj.xiaoyuzhou.axi.test-ir"
        let coordinator = KeychainSessionCoordinator(service: service, operations: secItem, coordinationDirectory: dir)
        if let seeded {
            try coordinator.save(seeded)
        }
        let transport = XYZAXIURLSessionTransport(protocolClasses: [IRMockURLProtocol.self])
        let deps = AuthServiceDependencies(
            io: FakeTerminalIO(hasPrivateTerminal: false),
            transport: transport,
            keychainOperations: secItem,
            coordinationDirectory: dir,
            environment: [KeychainConfiguration.serviceEnvVar: service],
            clock: { Date(timeIntervalSince1970: 1_765_000_000) }
        )
        try await body(deps, coordinator, secItem)
    }

    @Test("Allowlist enforces pinned top-list categories and rejects arbitrary queries")
    func topListQueryAllowlist() throws {
        for category in ["HOT_EPISODES_IN_24_HOURS", "SKYROCKET_EPISODES", "NEW_STAR_EPISODES"] {
            let url = try #require(URL(string: "https://api.xiaoyuzhoufm.com/v1/top-list/get?category=\(category)"))
            var req = URLRequest(url: url)
            req.httpMethod = "GET"
            try XYZAXINetworkPolicy.validate(request: req, operation: .topListGet)
            #expect(try XYZAXINetworkPolicy.resolveOperation(url: url, method: "GET") == .topListGet)
        }
        let badURLs = [
            "https://api.xiaoyuzhoufm.com/v1/top-list/get",
            "https://api.xiaoyuzhoufm.com/v1/top-list/get?category=UNKNOWN",
            "https://api.xiaoyuzhoufm.com/v1/top-list/get?category=HOT_EPISODES_IN_24_HOURS&extra=1",
            "https://api.xiaoyuzhoufm.com/v2/inbox/list?limit=20",
        ]
        for raw in badURLs {
            let url = try #require(URL(string: raw))
            #expect(throws: ExporterError.self) {
                _ = try XYZAXINetworkPolicy.resolveOperation(url: url, method: raw.contains("inbox") ? "POST" : "GET")
            }
        }
    }

    @Test("inbox list fetches paginated updates, selects minimal/optional fields, flags truncation, handles null/empty pid and cursors, and leaks no secrets")
    func inboxListPaginationAndFields() async throws {
        try await withDependencies { deps, _, _ in
            IRMockURLProtocol.reset { req in
                #expect(req.url.path == "/v2/inbox/list")
                #expect(req.method == "POST")
                #expect(req.headers["x-jike-access-token"] == "INBOX_SECRET_ACCESS_1")
                #expect(req.headers["x-jike-device-id"] == "INBOX-DEVICE-ID-1")
                let body = req.bodyJSON ?? [:]
                if let loadMoreKey = body["loadMoreKey"] as? [String: Any] {
                    #expect(loadMoreKey["id"] as? String == "ep-1")
                    #expect(loadMoreKey["pubDate"] as? String == "2026-12-08T10:00:00Z")
                    return .response(status: 200, headers: [:], body: jsonData([
                        "data": [
                            [
                                "eid": "ep-2",
                                "pid": NSNull(),
                                "title": "Second Update",
                                "duration": 0,
                                "pubDate": "2026-12-08T08:00:00Z",
                                "description": String(repeating: "d", count: 1200),
                                "podcast": ["pid": "pod-2", "title": "Show Two"],
                            ],
                        ],
                        "loadMoreKey": "",
                    ]))
                }
                #expect(body["limit"] as? Int == 15)
                return .response(status: 200, headers: [:], body: jsonData([
                    "data": [
                        [
                            "eid": "ep-1",
                            "pid": "",
                            "title": "First Update",
                            "duration": 1845,
                            "pubDate": "2026-12-08T10:00:00Z",
                            "description": String(repeating: "d", count: 1200),
                            "podcast": ["pid": "pod-1", "title": "Show One"],
                        ],
                    ],
                    "loadMoreKey": ["id": "ep-1", "pubDate": "2026-12-08T10:00:00Z"],
                ]))
            }

            let page1TOON = await CLI.runAsync(["inbox", "list", "--limit", "15"], dependencies: deps)
            #expect(page1TOON.exitCode == 0)
            #expect(page1TOON.output.contains("source: inbox"))
            #expect(page1TOON.output.contains("empty: false"))
            #expect(page1TOON.output.contains("has_more: true"))
            #expect(page1TOON.output.contains("description_truncated: false"))
            #expect(page1TOON.output.contains("rows[1]{eid,title,podcast_title,pub_date}:"))
            #expect(page1TOON.output.contains("ep-1,First Update,Show One,\"2026-12-08T10:00:00Z\""))
            for secret in ["INBOX_SECRET_ACCESS_1", "INBOX_SECRET_REFRESH_1", "INBOX-DEVICE-ID-1"] {
                #expect(!page1TOON.output.contains(secret))
            }

            let page1JSONRes = await CLI.runAsync(["inbox", "list", "--limit", "15", "--fields", "eid,pid", "--format", "json"], dependencies: deps)
            #expect(page1JSONRes.exitCode == 0)
            let page1JSON = try parseJSON(page1JSONRes.output)
            #expect(page1JSON["returned"] as? Int == 1)
            #expect(page1JSON["has_more"] as? Bool == true)
            #expect(page1JSON["description_truncated"] as? Bool == false)
            #expect(((page1JSON["rows"] as? [[String: Any]])?.first?["pid"] as? String) == "pod-1")
            let cursor = try #require(page1JSON["next_cursor"] as? String)
            #expect(cursor.hasPrefix("cur1:"))

            let page2Res = await CLI.runAsync([
                "inbox", "list", "--cursor", cursor,
                "--fields", "eid,duration_seconds,pid,description",
                "--format", "json",
            ], dependencies: deps)
            #expect(page2Res.exitCode == 0)
            let page2JSON = try parseJSON(page2Res.output)
            #expect(page2JSON["has_more"] as? Bool == false)
            #expect(page2JSON["next_cursor"] is NSNull)
            #expect(page2JSON["stop_reason"] as? String == "complete")
            #expect(page2JSON["description_truncated"] as? Bool == true)
            let help2 = (page2JSON["help"] as? [String]) ?? []
            #expect(help2.contains { $0.contains("1,000 characters") })
            let rows2 = try #require(page2JSON["rows"] as? [[String: Any]])
            #expect(rows2.count == 1)
            #expect(rows2[0]["eid"] as? String == "ep-2")
            #expect(rows2[0]["duration_seconds"] as? Int == 0)
            #expect(rows2[0]["pid"] as? String == "pod-2")
            #expect((rows2[0]["description"] as? String)?.count == 1000)

            // Explicit empty state
            IRMockURLProtocol.reset { _ in
                .response(status: 200, headers: [:], body: jsonData(["data": []]))
            }
            let emptyRes = await CLI.runAsync(["inbox", "list", "--format", "json"], dependencies: deps)
            #expect(emptyRes.exitCode == 0)
            let emptyJSON = try parseJSON(emptyRes.output)
            #expect(emptyJSON["empty"] as? Bool == true)
            #expect(emptyJSON["returned"] as? Int == 0)
            #expect(emptyJSON["has_more"] as? Bool == false)
            #expect((emptyJSON["rows"] as? [Any])?.isEmpty == true)

            // Self-loop cursor protection on inbox list
            IRMockURLProtocol.reset { _ in
                .response(status: 200, headers: [:], body: jsonData([
                    "data": [],
                    "loadMoreKey": ["id": "ep-1", "pubDate": "2026-12-08T10:00:00Z"],
                ]))
            }
            let loopRes = await CLI.runAsync(["inbox", "list", "--cursor", cursor, "--format", "json"], dependencies: deps)
            #expect(loopRes.exitCode == 0)
            let loopJSON = try parseJSON(loopRes.output)
            #expect(loopJSON["stop_reason"] as? String == "cursor_loop")
            #expect(loopJSON["has_more"] as? Bool == false)
            #expect(loopJSON["next_cursor"] is NSNull)
        }
    }

    @Test("recommendations list wires hot/trending/new charts, editor picks, and discovery feed array/object shapes with chart-only rank and guardrails")
    func recommendationsAllKindsAndGuardrails() async throws {
        try await withDependencies { deps, _, _ in
            // 1. Hot, trending, new charts emit 1...N rank
            for (kind, category) in [
                ("hot", "HOT_EPISODES_IN_24_HOURS"),
                ("trending", "SKYROCKET_EPISODES"),
                ("new", "NEW_STAR_EPISODES"),
            ] {
                IRMockURLProtocol.reset { req in
                    #expect(req.url.path == "/v1/top-list/get")
                    #expect(req.method == "GET")
                    #expect(URLComponents(url: req.url, resolvingAgainstBaseURL: false)?.queryItems == [URLQueryItem(name: "category", value: category)])
                    return .response(status: 200, headers: [:], body: jsonData([
                        "data": [
                            "category": category,
                            "targetType": "EPISODE",
                            "items": [
                                ["item": ["eid": "\(kind)-1", "title": "\(kind) One", "podcast": ["title": "Pod A"], "pubDate": "2026-12-08T00:00:00Z"]],
                                ["item": ["eid": "\(kind)-2", "title": "\(kind) Two", "podcast": ["title": "Pod B"], "pubDate": "2026-12-07T00:00:00Z"]],
                            ],
                        ],
                        "loadMoreKey": "ignored",
                    ]))
                }
                let res = await CLI.runAsync([
                    "recommendations", "list", "--kind", kind,
                    "--fields", "rank,eid,title,podcast_title",
                    "--format", "json",
                ], dependencies: deps)
                #expect(res.exitCode == 0)
                let obj = try parseJSON(res.output)
                #expect(obj["kind"] as? String == kind)
                #expect(obj["pages_fetched"] as? Int == 1)
                #expect(obj["stop_reason"] as? String == "complete")
                #expect(obj["has_more"] as? Bool == false)
                let rows = try #require(obj["rows"] as? [[String: Any]])
                #expect(rows.compactMap { $0["eid"] as? String } == ["\(kind)-1", "\(kind)-2"])
                #expect(rows.compactMap { $0["rank"] as? Int } == [1, 2])
            }

            // 2. Editor picks pagination with string loadMoreKey, null rank, empty-string end, and description truncation
            IRMockURLProtocol.reset { req in
                #expect(req.url.path == "/v1/editor-pick/list-history")
                let body = req.bodyJSON ?? [:]
                if let key = body["loadMoreKey"] as? String {
                    #expect(key == "2026-12-07T00:00:00Z")
                    return .response(status: 200, headers: [:], body: jsonData([
                        "data": [["picks": [["episode": ["eid": "ed-2", "title": "Editor 2", "description": String(repeating: "x", count: 1050)]]]]],
                        "loadMoreKey": "   ",
                    ]))
                }
                return .response(status: 200, headers: [:], body: jsonData([
                    "data": [["picks": [["episode": ["eid": "ed-1", "title": "Editor 1", "pid": "", "podcast": ["pid": "pod-ed-1", "title": "Ed Show"]]]]]],
                    "loadMoreKey": "2026-12-07T00:00:00Z",
                ]))
            }
            let ed1 = await CLI.runAsync(["recommendations", "list", "--kind", "editor", "--fields", "rank,eid,pid", "--format", "json"], dependencies: deps)
            #expect(ed1.exitCode == 0)
            let ed1JSON = try parseJSON(ed1.output)
            #expect(ed1JSON["stop_reason"] as? String == "budget")
            #expect(ed1JSON["has_more"] as? Bool == true)
            let ed1Row = try #require((ed1JSON["rows"] as? [[String: Any]])?.first)
            #expect(ed1Row["rank"] is NSNull)
            #expect(ed1Row["pid"] as? String == "pod-ed-1")
            let edCursor = try #require(ed1JSON["next_cursor"] as? String)

            let ed2 = await CLI.runAsync(["recommendations", "list", "--kind", "editor", "--cursor", edCursor, "--fields", "rank,eid,description", "--format", "json"], dependencies: deps)
            #expect(ed2.exitCode == 0)
            let ed2JSON = try parseJSON(ed2.output)
            #expect(ed2JSON["stop_reason"] as? String == "complete")
            #expect(ed2JSON["has_more"] as? Bool == false)
            #expect(ed2JSON["description_truncated"] as? Bool == true)
            let ed2Row = try #require((ed2JSON["rows"] as? [[String: Any]])?.first)
            #expect(ed2Row["rank"] is NSNull)
            #expect(ed2Row["eid"] as? String == "ed-2")
            #expect((ed2Row["description"] as? String)?.count == 1000)

            // 3. For-you multi-page supporting BOTH live array-shaped target[].episode / data[].episode and object shapes
            let fyCalls = CounterBox()
            IRMockURLProtocol.reset { req in
                #expect(req.url.path == "/v1/discovery-feed/list")
                #expect(req.bodyJSON?["returnAll"] as? Bool == false)
                switch fyCalls.next() {
                case 1:
                    return .response(status: 200, headers: [:], body: jsonData([
                        "data": [["type": "BANNER", "data": [:]]],
                        "loadMoreKey": ["cursor": "A"],
                    ]))
                case 2:
                    return .response(status: 200, headers: [:], body: jsonData([
                        "data": [
                            ["type": "PRESET_CONTENT", "data": ["contents": [["episode": ["eid": "fy-1", "title": "Preset"]]]]],
                            ["type": "DISCOVERY_COLLECTION", "data": [
                                ["targetType": "PODCAST", "target": [["podcast": ["pid": "skip"]]]],
                                ["targetType": "EPISODE", "target": [["episode": ["eid": "fy-2", "title": "Array Coll 1"]], ["episode": ["eid": "fy-3", "title": "Array Coll 2"]]]],
                            ]],
                            ["type": "DISCOVERY_PICK", "data": [["episode": ["eid": "fy-4", "title": "Array Pick"]]]],
                        ],
                        "loadMoreKey": ["cursor": "B"],
                    ]))
                default:
                    return .response(status: 200, headers: [:], body: jsonData([
                        "data": [],
                        "loadMoreKey": ["cursor": "A"],
                    ]))
                }
            }
            let fyRes = await CLI.runAsync(["recommendations", "list", "--kind", "for-you", "--max-pages", "8", "--fields", "rank,eid,title", "--format", "json"], dependencies: deps)
            #expect(fyRes.exitCode == 0)
            let fyJSON = try parseJSON(fyRes.output)
            #expect(fyJSON["stop_reason"] as? String == "cursor_loop")
            #expect(fyJSON["pages_fetched"] as? Int == 3)
            #expect(fyJSON["has_more"] as? Bool == false)
            #expect(fyJSON["next_cursor"] is NSNull)
            let fyRows = try #require(fyJSON["rows"] as? [[String: Any]])
            #expect(fyRows.compactMap { $0["eid"] as? String } == ["fy-1", "fy-2", "fy-3", "fy-4"])
            #expect(fyRows.allSatisfy { $0["rank"] is NSNull })

            // 4. 8-page budget cap stops at 8 even when more pages exist
            let budgetPages = CounterBox()
            IRMockURLProtocol.reset { _ in
                let p = budgetPages.next()
                return .response(status: 200, headers: [:], body: jsonData([
                    "data": [["picks": [["episode": ["eid": "b-\(p)", "title": "Budget \(p)"]]]]],
                    "loadMoreKey": "page-\(p + 1)",
                ]))
            }
            let budgetRes = await CLI.runAsync(["recommendations", "list", "--kind", "editor", "--max-pages", "8", "--format", "json"], dependencies: deps)
            #expect(budgetRes.exitCode == 0)
            let budgetJSON = try parseJSON(budgetRes.output)
            #expect(budgetJSON["pages_fetched"] as? Int == 8)
            #expect(budgetJSON["stop_reason"] as? String == "budget")
            #expect(budgetJSON["has_more"] as? Bool == true)
            #expect((budgetJSON["next_cursor"] as? String)?.hasPrefix("cur1:") == true)
            #expect((budgetJSON["rows"] as? [[String: Any]])?.count == 8)
        }
    }

    @Test("Validation rejects invalid options, empty cursors, non-finite payloads, and sensitive arguments safely")
    func validationAndSensitiveArguments() async throws {
        try await withDependencies { deps, coordinator, _ in
            IRMockURLProtocol.reset { _ in
                Issue.record("Validation failures must not make network requests")
                return .response(status: 500, headers: [:], body: Data())
            }
            let invalidCommands: [[String]] = [
                ["inbox"],
                ["inbox", "unknown"],
                ["inbox", "list", "--limit", "0"],
                ["inbox", "list", "--limit", "101"],
                ["inbox", "list", "--cursor", "not-a-cursor"],
                ["inbox", "list", "--cursor", "cur1:bnVsbA"],
                ["inbox", "list", "--cursor", "cur1:IiI"],
                ["inbox", "list", "--cursor", "cur1:IiAgIg"],
                ["inbox", "list", "--fields", "eid,unknown"],
                ["inbox", "list", "--fields", "eid,eid"],
                ["inbox", "list", "--token", "SECRET_ARG_VALUE"],
                ["recommendations"],
                ["recommendations", "unknown"],
                ["recommendations", "list"],
                ["recommendations", "list", "--kind", "invalid"],
                ["recommendations", "list", "--kind", "hot", "--cursor", "cur1:eyJwYWdlIjoyfQ"],
                ["recommendations", "list", "--kind", "hot", "--max-pages", "2"],
                ["recommendations", "list", "--kind", "editor", "--max-pages", "0"],
                ["recommendations", "list", "--kind", "editor", "--max-pages", "9"],
                ["recommendations", "list", "--kind", "editor", "--access-token", "SECRET_TOKEN_VALUE"],
            ]
            for args in invalidCommands {
                let res = await CLI.runAsync(args + ["--format", "json"], dependencies: deps)
                #expect(res.exitCode == 2, "Expected exit 2 for \(args)")
                let obj = try parseJSON(res.output)
                #expect(obj["code"] as? String == "VALIDATION_ERROR")
                #expect(!res.output.contains("SECRET_ARG_VALUE"))
                #expect(!res.output.contains("SECRET_TOKEN_VALUE"))
                #expect(!res.output.contains("not-a-cursor"))
            }

            // Non-finite JSON payload throws Swift error cleanly without ObjC exception crash
            let client = XYZAXIAccountClient(transport: deps.transport, coordinator: coordinator)
            do {
                _ = try await client.performAuthenticatedRequest(
                    operation: .inboxList,
                    payload: ["limit": .number(.nan)]
                )
                Issue.record("Expected invalidArguments error for NaN payload")
            } catch let err as ExporterError {
                #expect(err.code == "invalid_arguments")
            }

            #expect(IRMockURLProtocol.recordedRequests().isEmpty)
        }
    }

    @Test("Auth multi-page single-refresh limit, not_logged_in, 403/1003 challenge, 429 preservation, and shape validation behave safely")
    func authErrorsAndFailures() async throws {
        // 1. Not logged in
        try await withDependencies(seeded: nil) { deps, _, _ in
            IRMockURLProtocol.reset { _ in
                Issue.record("Not logged in must not touch network")
                return .response(status: 500, headers: [:], body: Data())
            }
            for cmd in [["inbox", "list", "--format", "json"], ["recommendations", "list", "--kind", "hot", "--format", "json"]] {
                let res = await CLI.runAsync(cmd, dependencies: deps)
                #expect(res.exitCode == 1)
                let obj = try parseJSON(res.output)
                #expect(obj["code"] as? String == "NOT_LOGGED_IN")
            }
            #expect(IRMockURLProtocol.recordedRequests().isEmpty)
        }

        // 2. Multi-page 401 refresh limit: page 1 401 refreshes once, page 2 succeeds, page 3 401 latches AUTH_EXPIRED without a second refresh
        try await withDependencies { deps, coordinator, _ in
            let refreshCalls = CounterBox()
            let editorCalls = CounterBox()
            IRMockURLProtocol.reset { req in
                if req.url.path == "/app_auth_tokens.refresh" {
                    let count = refreshCalls.next()
                    #expect(count == 1)
                    return .response(
                        status: 200,
                        headers: ["x-jike-access-token": "NEW_ACCESS_MP", "x-jike-refresh-token": "NEW_REFRESH_MP"],
                        body: jsonData(["success": true])
                    )
                }
                let call = editorCalls.next()
                switch call {
                case 1:
                    return .response(status: 401, headers: [:], body: jsonData(["code": 401]))
                case 2:
                    #expect(req.headers["x-jike-access-token"] == "NEW_ACCESS_MP")
                    return .response(status: 200, headers: [:], body: jsonData([
                        "data": [["picks": [["episode": ["eid": "mp-1", "title": "MP 1"]]]]],
                        "loadMoreKey": "p2",
                    ]))
                case 3:
                    return .response(status: 200, headers: [:], body: jsonData([
                        "data": [["picks": [["episode": ["eid": "mp-2", "title": "MP 2"]]]]],
                        "loadMoreKey": "p3",
                    ]))
                default:
                    return .response(status: 401, headers: [:], body: jsonData(["code": 401]))
                }
            }
            let multiPage401 = await CLI.runAsync(["recommendations", "list", "--kind", "editor", "--max-pages", "3", "--format", "json"], dependencies: deps)
            #expect(multiPage401.exitCode == 1)
            let multiPageJSON = try parseJSON(multiPage401.output)
            #expect(multiPageJSON["code"] as? String == "AUTH_EXPIRED")
            #expect(IRMockURLProtocol.recordedRequests().filter { $0.url.path == "/app_auth_tokens.refresh" }.count == 1)
            let snap = try coordinator.sessionSnapshot()
            #expect(snap.credentials?.accessToken == "NEW_ACCESS_MP")
        }

        // 3. Single refresh on inbox list, 429 preserves credentials, 403 forbidden, 1003 challenge, category mismatch, and invalid nested pid
        try await withDependencies { deps, coordinator, _ in
            let attempts = CounterBox()
            IRMockURLProtocol.reset { req in
                if req.url.path == "/app_auth_tokens.refresh" {
                    return .response(
                        status: 200,
                        headers: ["x-jike-access-token": "NEW_ACCESS_2", "x-jike-refresh-token": "NEW_REFRESH_2"],
                        body: jsonData(["success": true])
                    )
                }
                if attempts.next() == 1 {
                    return .response(status: 401, headers: [:], body: jsonData(["code": 401]))
                }
                #expect(req.headers["x-jike-access-token"] == "NEW_ACCESS_2")
                return .response(status: 200, headers: [:], body: jsonData(["data": []]))
            }
            let refreshed = await CLI.runAsync(["inbox", "list", "--format", "json"], dependencies: deps)
            #expect(refreshed.exitCode == 0)
            let refreshedJSON = try parseJSON(refreshed.output)
            #expect(refreshedJSON["refreshed"] as? Bool == true)
            #expect(try coordinator.sessionSnapshot().credentials?.accessToken == "NEW_ACCESS_2")

            IRMockURLProtocol.reset { _ in
                .response(status: 429, headers: ["Retry-After": "10"], body: jsonData(["code": 429]))
            }
            let rateLimited = await CLI.runAsync(["recommendations", "list", "--kind", "hot", "--format", "json"], dependencies: deps)
            #expect(rateLimited.exitCode == 1)
            #expect(try parseJSON(rateLimited.output)["code"] as? String == "HTTP_FAILURE")
            #expect(try coordinator.sessionSnapshot().credentials?.accessToken == "NEW_ACCESS_2")

            IRMockURLProtocol.reset { _ in
                .response(status: 403, headers: [:], body: jsonData(["code": 403, "message": "forbidden"]))
            }
            let forbidden = await CLI.runAsync(["inbox", "list", "--format", "json"], dependencies: deps)
            #expect(forbidden.exitCode == 1)
            #expect(try parseJSON(forbidden.output)["code"] as? String == "FORBIDDEN")

            IRMockURLProtocol.reset { _ in
                .response(status: 400, headers: [:], body: jsonData(["code": 1003, "message": "slider"]))
            }
            let challenge = await CLI.runAsync(["inbox", "list", "--format", "json"], dependencies: deps)
            #expect(challenge.exitCode == 1)
            #expect(try parseJSON(challenge.output)["code"] as? String == "CAPTCHA_OR_CHALLENGE")

            IRMockURLProtocol.reset { _ in
                .response(status: 200, headers: [:], body: jsonData(["data": ["category": "WRONG", "targetType": "EPISODE", "items": []]]))
            }
            let mismatch = await CLI.runAsync(["recommendations", "list", "--kind", "hot", "--format", "json"], dependencies: deps)
            #expect(mismatch.exitCode == 1)
            #expect(try parseJSON(mismatch.output)["code"] as? String == "INVALID_RESPONSE_SHAPE")

            IRMockURLProtocol.reset { _ in
                .response(status: 200, headers: [:], body: jsonData(["data": [["eid": "ep-bad", "pid": "p1", "podcast": ["pid": 123, "title": "BadType"]]]]))
            }
            let badNestedPid = await CLI.runAsync(["inbox", "list", "--format", "json"], dependencies: deps)
            #expect(badNestedPid.exitCode == 1)
            #expect(try parseJSON(badNestedPid.output)["code"] as? String == "INVALID_RESPONSE_SHAPE")
        }
    }

    @Test("Contextual help works synchronously and asynchronously for inbox and recommendations")
    func helpAndSkillParity() async throws {
        try await withDependencies { deps, _, _ in
            IRMockURLProtocol.reset { _ in
                Issue.record("Help commands must not hit network")
                return .response(status: 500, headers: [:], body: Data())
            }
            for args in [
                ["inbox", "--help"],
                ["inbox", "list", "--help"],
                ["recommendations", "--help"],
                ["recommendations", "list", "--help"],
                ["--help"],
            ] {
                let syncToon = CLI.run(args)
                let syncJson = CLI.run(args + ["--format", "json"])
                let asyncToon = await CLI.runAsync(args, dependencies: deps)
                let asyncJson = await CLI.runAsync(args + ["--format", "json"], dependencies: deps)
                #expect(syncToon.exitCode == 0)
                #expect(syncJson.exitCode == 0)
                #expect(asyncToon.exitCode == 0)
                #expect(asyncJson.exitCode == 0)
                #expect(syncToon.output == asyncToon.output)
                let obj = try parseJSON(asyncJson.output)
                #expect(obj["usage"] as? String != nil)
            }
            #expect(CLI.run(["inbox", "list", "extra", "--help"]).exitCode == 2)
            #expect(CLI.run(["recommendations", "list", "extra", "--help"]).exitCode == 2)
            #expect(await CLI.runAsync(["inbox", "list", "extra", "--help"], dependencies: deps).exitCode == 2)
            #expect(await CLI.runAsync(["recommendations", "list", "extra", "--help"], dependencies: deps).exitCode == 2)
        }
    }
}
