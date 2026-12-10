import Foundation
import Testing
@testable import XiaoyuzhouExporterCore
@testable import XYZAXICore

private final class HSQMockProtocolState: @unchecked Sendable {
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
        let h = handler
        lock.unlock()
        return h
    }

    func snapshot() -> [RecordedRequest] {
        lock.lock()
        defer { lock.unlock() }
        return requests
    }
}

private final class HSQMockURLProtocol: URLProtocol, @unchecked Sendable {
    private static let state = HSQMockProtocolState()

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
            client?.urlProtocol(self, didFailWithError: NSError(domain: "HSQMockURLProtocol", code: -1))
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

private final class HSQStubIO: TerminalIO, @unchecked Sendable {
    let hasPrivateTerminal = false
    func writeStdout(_ text: String) {}
    func writeStderr(_ text: String) {}
    func readVisibleLine(prompt: String) -> String? { nil }
    func readHiddenLine(prompt: String) -> String? { nil }
}

private func parseJSONObject(_ output: String) throws -> [String: Any] {
    try #require(JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any])
}

@Suite("XIAO-58 account history, stats, queue list, and content-first home", .serialized)
struct HistoryStatsQueueTests {
    private func withSession(
        seeded: Bool = true,
        _ body: (AuthServiceDependencies, FakeSecItemClient, KeychainSessionCoordinator, URL) async throws -> Void
    ) async throws {
        let resolved = try #require(realpath(FileManager.default.temporaryDirectory.path, nil))
        defer { free(resolved) }
        let dir = URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
            .appendingPathComponent("xyz-hsq-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }

        let secItem = FakeSecItemClient()
        let coordinator = KeychainSessionCoordinator(operations: secItem, coordinationDirectory: dir)
        if seeded {
            try coordinator.save(StoredCredentials(
                accessToken: "HSQ_ACCESS_1",
                refreshToken: "HSQ_REFRESH_1",
                deviceId: "HSQ-DEV-1",
                savedAt: "2026-12-09T00:00:00Z"
            ))
        }
        let transport = XYZAXIURLSessionTransport(protocolClasses: [HSQMockURLProtocol.self])
        let deps = AuthServiceDependencies(
            io: HSQStubIO(),
            transport: transport,
            keychainOperations: secItem,
            coordinationDirectory: dir,
            environment: [:],
            clock: { Date(timeIntervalSince1970: 1_765_000_000) }
        )
        try await body(deps, secItem, coordinator, dir)
    }

    @Test("Account history list enforces <=20 progress batches, TOON/JSON parity, and zero vs null distinction")
    func accountHistoryListBatchingAndStates() async throws {
        try await withSession { deps, _, _, _ in
            let page1Episodes: [[String: Any]] = (1...15).map { idx in
                [
                    "episode": [
                        "eid": "ep-\(idx)",
                        "pid": "pod-\(idx)",
                        "title": idx == 1 ? "Title\twith\ncontrol" : "Episode \(idx)",
                        "duration": 1000 + idx,
                        "isFinished": idx == 2,
                        "podcast": ["pid": "pod-\(idx)", "title": "Podcast \(idx)"],
                    ]
                ]
            }
            let page2Episodes: [[String: Any]] = (16...25).map { idx in
                [
                    "episode": [
                        "eid": "ep-\(idx)",
                        "pid": "pod-\(idx)",
                        "title": "Episode \(idx)",
                        "duration": 2000 + idx,
                        "isFinished": false,
                        "podcast": ["pid": "pod-\(idx)", "title": "Podcast \(idx)"],
                    ]
                ]
            }

            let page1Data = jsonData([
                "data": page1Episodes,
                "loadMoreKey": "cursor-page-2",
            ])
            let page2Data = jsonData([
                "data": page2Episodes,
                "loadMoreKey": NSNull(),
            ])

            HSQMockURLProtocol.reset { req in
                switch req.url.path {
                case "/v1/episode-played/list-history":
                    let cursor = req.bodyJSON?["loadMoreKey"] as? String
                    if cursor == nil {
                        return .response(status: 200, headers: [:], body: page1Data)
                    }
                    #expect(cursor == "cursor-page-2")
                    return .response(status: 200, headers: [:], body: page2Data)
                case "/v1/playback-progress/list":
                    let eids = (req.bodyJSON?["eids"] as? [String]) ?? []
                    #expect(!eids.isEmpty && eids.count <= 20)
                    var rows: [[String: Any]] = []
                    for eid in eids {
                        let num = Int(eid.replacingOccurrences(of: "ep-", with: ""))!
                        switch num {
                        case 1:
                            rows.append(["eid": eid, "pid": "pod-1", "progress": 0, "playedAt": "2026-12-09T01:00:00Z"])
                        case 2:
                            rows.append(["eid": eid, "pid": "pod-2"]) // missing progress key
                        case 3:
                            rows.append(["eid": eid, "pid": "pod-3", "progress": NSNull()]) // explicit_null
                        case 4:
                            break // not_returned
                        case 5:
                            rows.append(["eid": eid, "pid": "WRONG-POD", "progress": 99]) // pid mismatch -> rejected_anomaly
                        case 6:
                            rows.append(["eid": eid, "pid": "pod-6", "progress": -5]) // negative -> rejected_anomaly
                        case 7:
                            rows.append(["eid": eid, "pid": "pod-7", "progress": 1e20]) // oversized -> rejected_anomaly
                        default:
                            rows.append(["eid": eid, "pid": "pod-\(num)", "progress": num * 10])
                        }
                    }
                    return .response(status: 200, headers: [:], body: jsonData(["data": rows]))
                default:
                    return .response(status: 404, headers: [:], body: Data())
                }
            }

            let res = await CLI.runAsync(["history", "list", "--limit", "25", "--format", "json"], dependencies: deps)
            #expect(res.exitCode == 1) // ep-4 not_returned is fine, ep-5 pid mismatch sets partial progress_coverage
            let obj = try parseJSONObject(res.output)
            #expect(obj["source"] as? String == "account")
            #expect(obj["returned"] as? Int == 25)
            #expect(obj["has_more"] as? Bool == false)
            #expect(obj["next_cursor"] is NSNull)
            #expect(obj["history_coverage"] as? String == "complete")
            #expect(obj["progress_coverage"] as? String == "partial")

            let rows = try #require(obj["rows"] as? [[String: Any]])
            #expect(rows.count == 25)
            #expect(rows[0].keys.sorted() == ["eid", "podcast_title", "progress_seconds", "title"])
            #expect(rows[0]["title"] as? String == "Title with control")
            #expect(rows[0]["progress_seconds"] as? Int == 0) // true zero
            #expect(rows[1]["progress_seconds"] is NSNull)
            #expect(rows[2]["progress_seconds"] is NSNull)
            #expect(rows[3]["progress_seconds"] is NSNull)
            #expect(rows[4]["progress_seconds"] is NSNull)

            let progressCalls = HSQMockURLProtocol.recordedRequests().filter { $0.url.path == "/v1/playback-progress/list" }
            #expect(progressCalls.count == 2)
            #expect((progressCalls[0].bodyJSON?["eids"] as? [String])?.count == 20)
            #expect((progressCalls[1].bodyJSON?["eids"] as? [String])?.count == 5)

            // Check --fields with progress_status in TOON format
            let toonRes = await CLI.runAsync([
                "history", "list", "--limit", "7", "--fields", "eid,progress_seconds,progress_status"
            ], dependencies: deps)
            #expect(toonRes.exitCode == 1)
            #expect(toonRes.output.contains("rows[7]{eid,progress_seconds,progress_status}:"))
            #expect(toonRes.output.contains("  ep-1,0,present\n"))
            #expect(toonRes.output.contains("  ep-2,null,missing\n"))
            #expect(toonRes.output.contains("  ep-3,null,explicit_null\n"))
            #expect(toonRes.output.contains("  ep-4,null,not_returned\n"))
            #expect(toonRes.output.contains("  ep-5,null,rejected_anomaly\n"))
            #expect(toonRes.output.contains("  ep-6,null,rejected_anomaly\n"))
            #expect(toonRes.output.contains("  ep-7,null,rejected_anomaly\n"))
        }
    }

    @Test("Account history list cursor pagination, loop guard, recent, summary, and local --input compatibility")
    func historyRecentSummaryCursorAndLocalCompatibility() async throws {
        try await withSession { deps, _, _, dir in
            // 1. history list with --cursor and normal page boundary
            HSQMockURLProtocol.reset { req in
                switch req.url.path {
                case "/v1/episode-played/list-history":
                    #expect(req.bodyJSON?["loadMoreKey"] as? String == "page-2-token")
                    return .response(status: 200, headers: [:], body: jsonData([
                        "data": [
                            ["episode": ["eid": "ep-21", "pid": "pod-21", "title": "Twenty One", "podcast": ["pid": "pod-21", "title": "Show 21"]]],
                        ],
                        "loadMoreKey": "page-3-token",
                    ]))
                case "/v1/playback-progress/list":
                    return .response(status: 200, headers: [:], body: jsonData([
                        "data": [["eid": "ep-21", "pid": "pod-21", "progress": 42]],
                    ]))
                default:
                    return .response(status: 404, headers: [:], body: Data())
                }
            }
            let paged = await CLI.runAsync(["history", "list", "--cursor", "page-2-token", "--limit", "1", "--format", "json"], dependencies: deps)
            #expect(paged.exitCode == 0)
            let pagedJSON = try parseJSONObject(paged.output)
            #expect(pagedJSON["next_cursor"] as? String == "page-3-token")
            #expect(pagedJSON["has_more"] as? Bool == true)
            let pagedHelp = try #require(pagedJSON["help"] as? [String])
            #expect(pagedHelp.contains("Pass --cursor <next_cursor> to fetch the next page"))
            #expect(!pagedHelp.joined().contains("page-3-token"))

            // 1b. Mid-page slicing withholds next_cursor and adds limit hint
            HSQMockURLProtocol.reset { req in
                if req.url.path == "/v1/episode-played/list-history" {
                    return .response(status: 200, headers: [:], body: jsonData([
                        "data": [
                            ["episode": ["eid": "ep-a", "pid": "pod-a", "title": "A"]],
                            ["episode": ["eid": "ep-b", "pid": "pod-b", "title": "B"]],
                        ],
                        "loadMoreKey": "next-after-b",
                    ]))
                }
                return .response(status: 200, headers: [:], body: jsonData(["data": [["eid": "ep-a", "pid": "pod-a", "progress": 10]]]))
            }
            let sliced = await CLI.runAsync(["history", "list", "--limit", "1", "--format", "json"], dependencies: deps)
            #expect(sliced.exitCode == 0)
            let slicedJSON = try parseJSONObject(sliced.output)
            #expect(slicedJSON["truncated"] as? Bool == true)
            #expect(slicedJSON["next_cursor"] is NSNull)
            #expect((slicedJSON["help"] as? [String])?.contains("Increase --limit up to 100 to view more entries") == true)

            // 2. Repeated cursor anomaly and empty-page-with-cursor exit 1
            HSQMockURLProtocol.reset { _ in
                .response(status: 200, headers: [:], body: jsonData([
                    "data": [["episode": ["eid": "ep-loop", "pid": "pod-loop", "title": "Loop"]]],
                    "loadMoreKey": "page-2-token",
                ]))
            }
            let looped = await CLI.runAsync(["history", "list", "--cursor", "page-2-token", "--format", "json"], dependencies: deps)
            #expect(looped.exitCode == 1)
            #expect(try parseJSONObject(looped.output)["code"] as? String == "CURSOR_ANOMALY")

            HSQMockURLProtocol.reset { _ in
                .response(status: 200, headers: [:], body: jsonData([
                    "data": [],
                    "loadMoreKey": "ghost-cursor",
                ]))
            }
            let emptyWithCursor = await CLI.runAsync(["history", "list", "--format", "json"], dependencies: deps)
            #expect(emptyWithCursor.exitCode == 1)
            #expect(try parseJSONObject(emptyWithCursor.output)["code"] as? String == "CURSOR_ANOMALY")

            // 3. history recent takes 1 page, preserves missing first eid without skipping
            HSQMockURLProtocol.reset { req in
                #expect(req.url.path == "/v1/episode-played/list-history")
                return .response(status: 200, headers: [:], body: jsonData([
                    "data": [
                        ["episode": ["title": "Missing ID First"]],
                        ["episode": ["eid": "ep-second", "pid": "pod-2", "title": "Second"]],
                    ],
                    "loadMoreKey": "more-history",
                ]))
            }
            let recent = await CLI.runAsync(["history", "recent", "--format", "json"], dependencies: deps)
            #expect(recent.exitCode == 0)
            let recentJSON = try parseJSONObject(recent.output)
            let recentRows = try #require(recentJSON["rows"] as? [[String: Any]])
            #expect(recentRows.count == 1)
            #expect(recentRows[0]["eid"] is NSNull)
            #expect(recentRows[0]["title"] as? String == "Missing ID First")
            #expect(HSQMockURLProtocol.recordedRequests().count == 1)

            // 4. history summary respects --max-pages 2 default and computes counts
            HSQMockURLProtocol.reset { req in
                let cursor = req.bodyJSON?["loadMoreKey"] as? String
                if cursor == nil {
                    return .response(status: 200, headers: [:], body: jsonData([
                        "data": [
                            ["episode": ["eid": "ep-1", "pid": "pod-a", "title": "One"]],
                            ["episode": ["eid": "ep-1", "pid": "pod-a", "title": "One again"]],
                        ],
                        "loadMoreKey": "c2",
                    ]))
                }
                return .response(status: 200, headers: [:], body: jsonData([
                    "data": [
                        ["episode": ["eid": "ep-2", "pid": "pod-b", "title": "Two"]],
                        ["episode": ["title": "No ID"]],
                    ],
                    "loadMoreKey": "c3",
                ]))
            }
            let summary = await CLI.runAsync(["history", "summary", "--format", "json"], dependencies: deps)
            #expect(summary.exitCode == 0)
            let summaryJSON = try parseJSONObject(summary.output)
            #expect(summaryJSON["pages_fetched"] as? Int == 2)
            #expect(summaryJSON["history_count"] as? Int == 4)
            #expect(summaryJSON["distinct_episode_count"] as? Int == 2)
            #expect(summaryJSON["missing_episode_id_count"] as? Int == 1)
            #expect(summaryJSON["duplicate_episode_id_count"] as? Int == 1)
            #expect(summaryJSON["distinct_podcast_count"] as? Int == 2)
            #expect(summaryJSON["has_more"] as? Bool == true)
            #expect(summaryJSON["history_coverage"] as? String == "partial")

            // 5. Local 1.0.0 snapshot via --input works cleanly via runAsync without network
            HSQMockURLProtocol.reset { _ in
                Issue.record("--input must not touch network")
                return .response(status: 500, headers: [:], body: Data())
            }
            let localFile = dir.appendingPathComponent("local-1.0.0.json")
            try HistoryTests().snapshot().write(to: localFile)
            let localRes = await CLI.runAsync(["history", "list", "--input", localFile.path, "--format", "json"], dependencies: deps)
            #expect(localRes.exitCode == 0)
            #expect(try parseJSONObject(localRes.output)["source"] as? String == "local_export")

            // 6. Conflicting --input + --cursor fails with exit 2
            let conflict = await CLI.runAsync(["history", "list", "--input", localFile.path, "--cursor", "c1"], dependencies: deps)
            #expect(conflict.exitCode == 2)
        }
    }

    @Test("stats reads profile uid and user-stats without leaking uid, distinguishing 0, missing, null, and invalid")
    func statsValuesAndSanitization() async throws {
        try await withSession { deps, _, _, _ in
            let cases: [(name: String, statsBody: [String: Any], exitCode: Int32, expectedStatus: String, expectedSeconds: Int?)] = [
                ("positive", ["data": ["totalPlayedSeconds": 3665, "subscriptionCount": 12, "followingCount": 0, "followerCount": 4]], 0, "present", 3665),
                ("true_zero", ["data": ["totalPlayedSeconds": 0]], 0, "present", 0),
                ("missing", ["data": ["subscriptionCount": 3]], 0, "missing", nil),
                ("explicit_null", ["data": ["totalPlayedSeconds": NSNull()]], 0, "explicit_null", nil),
                ("negative_invalid", ["data": ["totalPlayedSeconds": -10]], 1, "invalid_value", nil),
            ]

            for item in cases {
                let statsBodyData = jsonData(item.statsBody)
                HSQMockURLProtocol.reset { req in
                    switch req.url.path {
                    case "/v1/profile/get":
                        return .response(status: 200, headers: [:], body: jsonData(["data": ["uid": "SECRET_UID_123"]]))
                    case "/v1/user-stats/get":
                        #expect(URLComponents(url: req.url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "uid" })?.value == "SECRET_UID_123")
                        return .response(status: 200, headers: [:], body: statsBodyData)
                    default:
                        return .response(status: 404, headers: [:], body: Data())
                    }
                }

                let res = await CLI.runAsync(["stats", "--format", "json"], dependencies: deps)
                #expect(res.exitCode == item.exitCode, "Case \(item.name)")
                #expect(!res.output.contains("SECRET_UID_123"), "UID leaked in case \(item.name)")
                #expect(!res.output.contains("HSQ_ACCESS_1"))
                let json = try parseJSONObject(res.output)
                #expect(json.keys.sorted() == ["source", "total_played_formatted", "total_played_seconds", "total_played_status"])
                #expect(json["total_played_status"] as? String == item.expectedStatus)
                if let expectedSeconds = item.expectedSeconds {
                    #expect(json["total_played_seconds"] as? Int == expectedSeconds)
                } else {
                    #expect(json["total_played_seconds"] is NSNull)
                    #expect(json["total_played_formatted"] is NSNull)
                }
            }

            // Custom --fields with subscription_count / following_count / uid_present
            HSQMockURLProtocol.reset { req in
                if req.url.path == "/v1/profile/get" {
                    return .response(status: 200, headers: [:], body: jsonData(["data": ["uid": "UID_2"]]))
                }
                return .response(status: 200, headers: [:], body: jsonData(["data": ["totalPlayedSeconds": 0, "subscriptionCount": 7, "followingCount": 0]]))
            }
            let toonStats = await CLI.runAsync(["stats", "--fields", "total_played_seconds,subscription_count,following_count,uid_present"], dependencies: deps)
            #expect(toonStats.exitCode == 0)
            #expect(toonStats.output == "total_played_seconds: 0\nsubscription_count: 7\nfollowing_count: 0\nuid_present: true\n")
        }
    }

    @Test("queue list resolves playlist, episode metadata, <=20 progress batches, remaining_seconds, and empty queue")
    func queueListRemainingDurationAndEmptyState() async throws {
        try await withSession { deps, _, _, _ in
            // 1. Empty queue makes no episode/get or playback-progress/list requests
            HSQMockURLProtocol.reset { req in
                #expect(req.url.path == "/v1/playlist/pull")
                return .response(status: 200, headers: [:], body: jsonData(["data": ["list": [], "sha": "sha-0"]]))
            }
            let emptyRes = await CLI.runAsync(["queue", "list", "--format", "json"], dependencies: deps)
            #expect(emptyRes.exitCode == 0)
            let emptyJSON = try parseJSONObject(emptyRes.output)
            #expect(emptyJSON["queue_count"] as? Int == 0)
            #expect((emptyJSON["rows"] as? [Any])?.isEmpty == true)
            #expect(HSQMockURLProtocol.recordedRequests().count == 1)

            // 2. Populated queue: remaining_seconds = max(0, duration - floor(progress)), unknown never -> 0
            HSQMockURLProtocol.reset { req in
                switch req.url.path {
                case "/v1/playlist/pull":
                    return .response(status: 200, headers: [:], body: jsonData([
                        "data": ["list": ["q1", "q2", "q3", "q4", "q5"], "sha": "sha-1"],
                    ]))
                case "/v1/episode/get":
                    let eid = URLComponents(url: req.url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "eid" })?.value ?? ""
                    switch eid {
                    case "q1":
                        return .response(status: 200, headers: [:], body: jsonData(["data": ["eid": "q1", "pid": "p1", "title": "Fractional", "duration": 100, "podcast": ["pid": "p1", "title": "Show 1"]]]))
                    case "q2":
                        return .response(status: 200, headers: [:], body: jsonData(["data": ["eid": "q2", "pid": "p2", "title": "Finished", "duration": 100, "podcast": ["pid": "p2", "title": "Show 2"]]]))
                    case "q3":
                        return .response(status: 200, headers: [:], body: jsonData(["data": ["eid": "q3", "pid": "p3", "title": "Unplayed Zero", "duration": 600, "podcast": ["pid": "p3", "title": "Show 3"]]]))
                    case "q4":
                        return .response(status: 200, headers: [:], body: jsonData(["data": ["eid": "q4", "pid": "p4", "title": "No Progress", "duration": 300, "podcast": ["pid": "p4", "title": "Show 4"]]]))
                    default:
                        return .response(status: 200, headers: [:], body: jsonData(["data": ["eid": eid, "pid": "p5", "title": "No Duration", "podcast": ["pid": "p5", "title": "Show 5"]]]))
                    }
                case "/v1/playback-progress/list":
                    return .response(status: 200, headers: [:], body: jsonData([
                        "data": [
                            ["eid": "q1", "pid": "p1", "progress": 10.7],
                            ["eid": "q2", "pid": "p2", "progress": 120],
                            ["eid": "q3", "pid": "p3", "progress": 0],
                            ["eid": "q4", "pid": "p4"], // missing progress
                            ["eid": "q5", "pid": "p5", "progress": 50],
                        ],
                    ]))
                default:
                    return .response(status: 404, headers: [:], body: Data())
                }
            }

            let queueRes = await CLI.runAsync(["queue", "list", "--format", "json"], dependencies: deps)
            #expect(queueRes.exitCode == 0)
            let queueJSON = try parseJSONObject(queueRes.output)
            #expect(queueJSON["queue_count"] as? Int == 5)
            #expect(queueJSON["progress_coverage"] as? String == "complete")
            let qRows = try #require(queueJSON["rows"] as? [[String: Any]])
            #expect(qRows.count == 5)
            #expect(qRows[0].keys.sorted() == ["eid", "podcast_title", "remaining_seconds", "title"])
            #expect(qRows[0]["remaining_seconds"] as? Int == 90)  // 100 - floor(10.7)
            #expect(qRows[1]["remaining_seconds"] as? Int == 0)   // clamped to true 0
            #expect(qRows[2]["remaining_seconds"] as? Int == 600) // progress 0
            #expect(qRows[3]["remaining_seconds"] is NSNull)      // missing progress -> null
            #expect(qRows[4]["remaining_seconds"] is NSNull)      // missing duration -> null

            // 3. Oversized (>=2^63 / 1e20) or negative progress never crashes and leaves remaining_seconds null,
            //    and >20 queued episodes chunk /v1/playback-progress/list into <=20 batches.
            let batchIDs = (1...25).map { "qb-\($0)" }
            let pull25Data = jsonData(["data": ["list": batchIDs, "sha": "sha-25"]])
            HSQMockURLProtocol.reset { req in
                switch req.url.path {
                case "/v1/playlist/pull":
                    return .response(status: 200, headers: [:], body: pull25Data)
                case "/v1/episode/get":
                    let eid = URLComponents(url: req.url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "eid" })?.value ?? ""
                    return .response(status: 200, headers: [:], body: jsonData([
                        "data": ["eid": eid, "pid": "p-\(eid)", "title": "Queue \(eid)", "duration": 500, "podcast": ["pid": "p-\(eid)", "title": "Show"]],
                    ]))
                case "/v1/playback-progress/list":
                    let eids = (req.bodyJSON?["eids"] as? [String]) ?? []
                    #expect(!eids.isEmpty && eids.count <= 20)
                    let rows: [[String: Any]] = eids.map { eid in
                        if eid == "qb-1" {
                            return ["eid": eid, "pid": "p-\(eid)", "progress": 1e20]
                        }
                        if eid == "qb-2" {
                            return ["eid": eid, "pid": "p-\(eid)", "progress": 1e19]
                        }
                        if eid == "qb-3" {
                            return ["eid": eid, "pid": "p-\(eid)", "progress": -1]
                        }
                        return ["eid": eid, "pid": "p-\(eid)", "progress": 100]
                    }
                    return .response(status: 200, headers: [:], body: jsonData(["data": rows]))
                default:
                    return .response(status: 404, headers: [:], body: Data())
                }
            }

            let queue25Res = await CLI.runAsync(["queue", "list", "--limit", "25", "--format", "json"], dependencies: deps)
            #expect(queue25Res.exitCode == 1)
            let queue25JSON = try parseJSONObject(queue25Res.output)
            #expect(queue25JSON["returned"] as? Int == 25)
            #expect(queue25JSON["progress_coverage"] as? String == "partial")
            let q25Rows = try #require(queue25JSON["rows"] as? [[String: Any]])
            #expect(q25Rows[0]["remaining_seconds"] is NSNull) // 1e20 rejected without overflow crash
            #expect(q25Rows[1]["remaining_seconds"] is NSNull) // 1e19 rejected without overflow crash
            #expect(q25Rows[2]["remaining_seconds"] is NSNull) // negative rejected
            #expect(q25Rows[3]["remaining_seconds"] as? Int == 400)
            #expect(AccountCommandSupport.ProgressNumber.decimal(9_223_372_036_854_775_808.0).flooredInt == nil)
            let qProgressCalls = HSQMockURLProtocol.recordedRequests().filter { $0.url.path == "/v1/playback-progress/list" }
            #expect(qProgressCalls.count == 2)
            #expect((qProgressCalls[0].bodyJSON?["eids"] as? [String])?.count == 20)
            #expect((qProgressCalls[1].bodyJSON?["eids"] as? [String])?.count == 5)
        }
    }

    @Test("Content-first home handles not_logged_in offline, authenticated summary, partial degradation, and 401 coalescing")
    func contentFirstHomeAnd401Coalescing() async throws {
        // 1. Not logged in: zero network calls
        try await withSession(seeded: false) { deps, _, _, _ in
            HSQMockURLProtocol.reset { _ in
                Issue.record("Unauthenticated home must make zero network calls")
                return .response(status: 500, headers: [:], body: Data())
            }
            let homeUnauth = await CLI.runAsync(["--format", "json"], dependencies: deps)
            #expect(homeUnauth.exitCode == 0)
            let obj = try parseJSONObject(homeUnauth.output)
            #expect(obj["status"] as? String == "not_logged_in")
            #expect(obj["authenticated"] as? Bool == false)
            #expect(HSQMockURLProtocol.recordedRequests().isEmpty)
        }

        // 2. Authenticated home with 401 -> single coalesced refresh across concurrent domain tasks!
        try await withSession(seeded: true) { deps, _, coordinator, _ in
            final class RefreshTracker: @unchecked Sendable {
                private let lock = NSLock()
                var refreshCalls = 0
                func incRefresh() -> Int { lock.withLock { refreshCalls += 1; return refreshCalls } }
            }
            let tracker = RefreshTracker()

            HSQMockURLProtocol.reset { req in
                if req.url.path == "/app_auth_tokens.refresh" {
                    let count = tracker.incRefresh()
                    #expect(count == 1, "Concurrent 401s must coalesce into a single refresh")
                    return .response(
                        status: 200,
                        headers: ["x-jike-access-token": "HSQ_FRESH_A", "x-jike-refresh-token": "HSQ_FRESH_R"],
                        body: jsonData(["success": true])
                    )
                }
                if req.headers["x-jike-access-token"] == "HSQ_ACCESS_1" {
                    return .response(status: 401, headers: [:], body: jsonData(["code": 401]))
                }
                #expect(req.headers["x-jike-access-token"] == "HSQ_FRESH_A")
                switch req.url.path {
                case "/v1/episode-played/list-history":
                    return .response(status: 200, headers: [:], body: jsonData([
                        "data": [["episode": ["eid": "h1", "pid": "p1", "title": "Recent One", "podcast": ["pid": "p1", "title": "Pod"]]]],
                    ]))
                case "/v1/playback-progress/list":
                    return .response(status: 200, headers: [:], body: jsonData([
                        "data": [["eid": "h1", "pid": "p1", "progress": 120]],
                    ]))
                case "/v1/profile/get":
                    return .response(status: 200, headers: [:], body: jsonData(["data": ["uid": "HOME_UID"]]))
                case "/v1/user-stats/get":
                    return .response(status: 200, headers: [:], body: jsonData(["data": ["totalPlayedSeconds": 7260]]))
                case "/v1/playlist/pull":
                    return .response(status: 200, headers: [:], body: jsonData(["data": ["list": ["q1", "q2"]]]))
                default:
                    return .response(status: 404, headers: [:], body: Data())
                }
            }

            let homeRes = await CLI.runAsync(["--format", "json"], dependencies: deps)
            #expect(homeRes.exitCode == 0)
            let json = try parseJSONObject(homeRes.output)
            #expect(json["status"] as? String == "authenticated")
            #expect(json["authenticated"] as? Bool == true)
            #expect(json["total_played_seconds"] as? Int == 7260)
            #expect(json["total_played_formatted"] as? String == "2h 1m")
            #expect(json["queue_count"] as? Int == 2)
            #expect((json["recent_history"] as? [[String: Any]])?.count == 1)
            #expect(!homeRes.output.contains("HOME_UID"))
            #expect(!homeRes.output.contains("HSQ_FRESH_A"))
            #expect(try coordinator.sessionSnapshot().credentials?.accessToken == "HSQ_FRESH_A")

            // 2b. Partial degradation on home:
            // (a) stats 502 while history & queue succeed -> degraded: true, total_played_seconds: null
            HSQMockURLProtocol.reset { req in
                switch req.url.path {
                case "/v1/episode-played/list-history":
                    return .response(status: 200, headers: [:], body: jsonData([
                        "data": [["episode": ["eid": "h1", "pid": "p1", "title": "Recent One", "podcast": ["pid": "p1", "title": "Pod"]]]],
                    ]))
                case "/v1/playback-progress/list":
                    return .response(status: 200, headers: [:], body: jsonData([
                        "data": [["eid": "h1", "pid": "p1", "progress": 30]],
                    ]))
                case "/v1/profile/get":
                    return .response(status: 200, headers: [:], body: jsonData(["data": ["uid": "HOME_UID"]]))
                case "/v1/user-stats/get":
                    return .response(status: 502, headers: [:], body: Data())
                case "/v1/playlist/pull":
                    return .response(status: 200, headers: [:], body: jsonData(["data": ["list": ["q1"]]]))
                default:
                    return .response(status: 404, headers: [:], body: Data())
                }
            }
            let partialStatsHome = await CLI.runAsync(["--format", "json"], dependencies: deps)
            #expect(partialStatsHome.exitCode == 0)
            let partialStatsJSON = try parseJSONObject(partialStatsHome.output)
            #expect(partialStatsJSON["degraded"] as? Bool == true)
            #expect(partialStatsJSON["total_played_seconds"] is NSNull)
            #expect(partialStatsJSON["queue_count"] as? Int == 1)

            // (b) progress batch fails and stats returns negative totalPlayedSeconds -> degraded: true
            HSQMockURLProtocol.reset { req in
                switch req.url.path {
                case "/v1/episode-played/list-history":
                    return .response(status: 200, headers: [:], body: jsonData([
                        "data": [["episode": ["eid": "h1", "pid": "p1", "title": "Recent One", "podcast": ["pid": "p1", "title": "Pod"]]]],
                    ]))
                case "/v1/playback-progress/list":
                    return .response(status: 500, headers: [:], body: Data())
                case "/v1/profile/get":
                    return .response(status: 200, headers: [:], body: jsonData(["data": ["uid": "HOME_UID"]]))
                case "/v1/user-stats/get":
                    return .response(status: 200, headers: [:], body: jsonData(["data": ["totalPlayedSeconds": -1]]))
                case "/v1/playlist/pull":
                    return .response(status: 200, headers: [:], body: jsonData(["data": ["list": []]]))
                default:
                    return .response(status: 404, headers: [:], body: Data())
                }
            }
            let partialProgHome = await CLI.runAsync(["--format", "json"], dependencies: deps)
            #expect(partialProgHome.exitCode == 0)
            let partialProgJSON = try parseJSONObject(partialProgHome.output)
            #expect(partialProgJSON["degraded"] as? Bool == true)
            #expect(partialProgJSON["total_played_seconds"] is NSNull)

            // 2c. Single-refresh-per-invocation invariant: after refreshing once on 401 in one client lifecycle,
            //     a subsequent request receiving 401 MUST NOT call /app_auth_tokens.refresh a second time.
            final class RefreshCount: @unchecked Sendable {
                private let lock = NSLock()
                var refreshCalls = 0
                var profileCalls = 0
                func incRefresh() -> Int { lock.withLock { refreshCalls += 1; return refreshCalls } }
                func incProfile() -> Int { lock.withLock { profileCalls += 1; return profileCalls } }
            }
            let singleRefreshTracker = RefreshCount()
            let transport = XYZAXIURLSessionTransport(protocolClasses: [HSQMockURLProtocol.self])
            let singleRefreshClient = XYZAXIAccountClient(transport: transport, coordinator: coordinator)
            HSQMockURLProtocol.reset { req in
                if req.url.path == "/app_auth_tokens.refresh" {
                    let c = singleRefreshTracker.incRefresh()
                    return .response(
                        status: 200,
                        headers: ["x-jike-access-token": "ONCE_A_\(c)", "x-jike-refresh-token": "ONCE_R_\(c)"],
                        body: jsonData(["success": true])
                    )
                }
                if req.url.path == "/v1/profile/get" {
                    let call = singleRefreshTracker.incProfile()
                    if call == 1 {
                        return .response(status: 401, headers: [:], body: jsonData(["code": 401]))
                    }
                    return .response(status: 200, headers: [:], body: jsonData(["data": ["uid": "U_SINGLE"]]))
                }
                return .response(status: 401, headers: [:], body: jsonData(["code": 401]))
            }
            let okFirst = try await singleRefreshClient.probeProfile()
            #expect(okFirst.refreshed == true)
            do {
                _ = try await singleRefreshClient.performAuthenticatedRequest(operation: .playlistPull, payload: [:])
                Issue.record("Second 401 in same invocation must fail with authExpired without refreshing again")
            } catch let err as ExporterError {
                #expect(err == .authExpired(operation: XYZAXIOperation.playlistPull.rawValue))
            }
            #expect(singleRefreshTracker.refreshCalls == 1)
            #expect(await singleRefreshClient.latchedTerminalError == .authExpired(operation: XYZAXIOperation.playlistPull.rawValue))

            // 3. Challenge 1003 short-circuits cleanly on stats/queue/history
            HSQMockURLProtocol.reset { _ in
                .response(status: 400, headers: [:], body: jsonData(["code": 1003, "message": "slider required"]))
            }
            for cmd in [["stats", "--format", "json"], ["queue", "list", "--format", "json"], ["history", "list", "--format", "json"]] {
                let blocked = await CLI.runAsync(cmd, dependencies: deps)
                #expect(blocked.exitCode == 1)
                #expect(try parseJSONObject(blocked.output)["code"] as? String == "CAPTCHA_OR_CHALLENGE")
            }

            // 4. Validation rejects invalid/sensitive args without echoing markers
            let secret = "SECRET_TOKEN_XYZ_999"
            for badArgs in [
                ["history", "list", "--access-token", secret],
                ["history", "recent", "--limit", "2"],
                ["history", "summary", "--fields", "eid"],
                ["stats", "--unknown", secret],
                ["queue", "unknown", "ep-1"],
                ["queue", "list", secret],
            ] {
                let bad = await CLI.runAsync(badArgs, dependencies: deps)
                #expect(bad.exitCode == 2)
                #expect(!bad.output.contains(secret))
            }
        }
    }
}
