import Foundation
import Testing
@testable import XiaoyuzhouExporterCore
@testable import XYZAXICore

private final class CWMockProtocolState: @unchecked Sendable {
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

private final class CWMockURLProtocol: URLProtocol, @unchecked Sendable {
    private static let state = CWMockProtocolState()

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
            client?.urlProtocol(self, didFailWithError: NSError(domain: "CWMockURLProtocol", code: -1))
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

private final class CWStubIO: TerminalIO, @unchecked Sendable {
    let hasPrivateTerminal = false
    func writeStdout(_ text: String) {}
    func writeStderr(_ text: String) {}
    func readVisibleLine(prompt: String) -> String? {
        Issue.record("Interactive prompt forbidden in cloud-write commands")
        return nil
    }
    func readHiddenLine(prompt: String) -> String? {
        Issue.record("Interactive hidden prompt forbidden in cloud-write commands")
        return nil
    }
}

private final class CounterBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        value += 1
        return value
    }
}

private func parseJSONObject(_ output: String) throws -> [String: Any] {
    try #require(JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any])
}

private func isRFC3339Timestamp(_ raw: String) -> Bool {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if formatter.date(from: raw) != nil { return true }
    let plain = ISO8601DateFormatter()
    plain.formatOptions = [.withInternetDateTime]
    return plain.date(from: raw) != nil
}

@Suite("XIAO-61 idempotent cloud writes (queue add/remove & progress set)", .serialized)
struct CloudWritesTests {
    private func withSession(
        seeded: Bool = true,
        _ body: (AuthServiceDependencies, FakeSecItemClient, KeychainSessionCoordinator, URL) async throws -> Void
    ) async throws {
        let resolved = try #require(realpath(FileManager.default.temporaryDirectory.path, nil))
        defer { free(resolved) }
        let dir = URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
            .appendingPathComponent("xyz-cw-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }

        let secItem = FakeSecItemClient()
        let coordinator = KeychainSessionCoordinator(operations: secItem, coordinationDirectory: dir)
        if seeded {
            try coordinator.save(StoredCredentials(
                accessToken: "CW_ACCESS_1",
                refreshToken: "CW_REFRESH_1",
                deviceId: "CW-DEV-1",
                savedAt: "2026-12-09T00:00:00Z"
            ))
        }
        let transport = XYZAXIURLSessionTransport(protocolClasses: [CWMockURLProtocol.self])
        let deps = AuthServiceDependencies(
            io: CWStubIO(),
            transport: transport,
            keychainOperations: secItem,
            coordinationDirectory: dir,
            environment: [:],
            clock: { Date(timeIntervalSince1970: 1_765_000_000.123) }
        )
        try await body(deps, secItem, coordinator, dir)
    }

    @Test("queue add/remove enforce sha optimistic lock, idempotent noop exit 0, reverse-index removal, and read-back verification")
    func queueAddAndRemoveLifecycle() async throws {
        try await withSession { deps, _, _, _ in
            // 1. queue add e3 -> pull(sha-10) -> patch(add pos 0) -> ACK -> readback pull(sha-11)
            let pullCounter = CounterBox()
            CWMockURLProtocol.reset { req in
                switch req.url.path {
                case "/v1/playlist/pull":
                    let n = pullCounter.next()
                    if n == 1 {
                        return .response(status: 200, headers: [:], body: jsonData(["data": ["list": ["e1", "e2"], "sha": "sha-10"]]))
                    }
                    return .response(status: 200, headers: [:], body: jsonData(["data": ["list": ["e3", "e1", "e2"], "sha": "sha-11"]]))
                case "/v1/playlist/patch":
                    #expect(req.headers["x-jike-device-id"] == "CW-DEV-1")
                    #expect(req.headers["x-jike-device-name"] == "xyz-axi")
                    #expect(req.headers["x-jike-access-token"] == "CW_ACCESS_1")
                    let body = req.bodyJSON ?? [:]
                    #expect(body["base"] as? String == "sha-10")
                    let reqID = body["id"] as? String ?? ""
                    #expect(!reqID.isEmpty)
                    let ops = body["ops"] as? [[String: Any]] ?? []
                    #expect(ops.count == 1)
                    #expect(ops.first?["action"] as? String == "add")
                    #expect(ops.first?["item"] as? String == "e3")
                    #expect(ops.first?["pos"] as? Int == 0)
                    return .response(status: 200, headers: [:], body: jsonData([
                        "data": ["kind": "ACK", "id": reqID, "sha": "sha-11"],
                    ]))
                default:
                    return .response(status: 404, headers: [:], body: Data())
                }
            }

            let addRes = await CLI.runAsync(["queue", "add", "e3", "--format", "json"], dependencies: deps)
            #expect(addRes.exitCode == 0)
            let addJSON = try parseJSONObject(addRes.output)
            #expect(addJSON["action"] as? String == "add")
            #expect(addJSON["eid"] as? String == "e3")
            #expect(addJSON["status"] as? String == "added")
            #expect(addJSON["in_queue"] as? Bool == true)
            #expect(addJSON["changed"] as? Bool == true)
            #expect(addJSON["verified"] as? Bool == true)
            #expect(addJSON["attempts"] as? Int == 1)
            #expect(addJSON["queue_count"] as? Int == 3)
            #expect(addJSON["sha"] as? String == "sha-11")

            // 2. Idempotent queue add when already present -> 0 patch calls, exit 0 noop (TOON parity check)
            CWMockURLProtocol.reset { req in
                #expect(req.url.path == "/v1/playlist/pull")
                return .response(status: 200, headers: [:], body: jsonData(["data": ["list": ["e3", "e1", "e2"], "sha": "sha-11"]]))
            }
            let noopAdd = await CLI.runAsync(["queue", "add", "e3"], dependencies: deps)
            #expect(noopAdd.exitCode == 0)
            #expect(noopAdd.output.contains("status: noop"))
            #expect(noopAdd.output.contains("in_queue: true"))
            #expect(noopAdd.output.contains("changed: false"))
            #expect(CWMockURLProtocol.recordedRequests().count == 1)

            // 3. queue remove removes duplicate occurrences in reverse index order, then confirms absence on read-back
            let removePullCounter = CounterBox()
            CWMockURLProtocol.reset { req in
                switch req.url.path {
                case "/v1/playlist/pull":
                    let n = removePullCounter.next()
                    if n == 1 {
                        return .response(status: 200, headers: [:], body: jsonData(["data": ["list": ["e3", "e1", "e3"], "sha": "sha-12"]]))
                    }
                    return .response(status: 200, headers: [:], body: jsonData(["data": ["list": ["e1"], "sha": "sha-13"]]))
                case "/v1/playlist/patch":
                    let body = req.bodyJSON ?? [:]
                    #expect(body["base"] as? String == "sha-12")
                    let reqID = body["id"] as? String ?? ""
                    let ops = body["ops"] as? [[String: Any]] ?? []
                    #expect(ops.count == 2)
                    if ops.count == 2 {
                        #expect(ops[0]["action"] as? String == "rem")
                        #expect(ops[0]["item"] as? String == "e3")
                        #expect(ops[0]["pos"] as? Int == 2)
                        #expect(ops[1]["action"] as? String == "rem")
                        #expect(ops[1]["item"] as? String == "e3")
                        #expect(ops[1]["pos"] as? Int == 0)
                    }
                    return .response(status: 200, headers: [:], body: jsonData([
                        "data": ["kind": "ACK", "id": reqID, "sha": "sha-13"],
                    ]))
                default:
                    return .response(status: 404, headers: [:], body: Data())
                }
            }
            let removeRes = await CLI.runAsync(["queue", "remove", "e3", "--format", "json"], dependencies: deps)
            #expect(removeRes.exitCode == 0)
            let removeJSON = try parseJSONObject(removeRes.output)
            #expect(removeJSON["status"] as? String == "removed")
            #expect(removeJSON["in_queue"] as? Bool == false)
            #expect(removeJSON["changed"] as? Bool == true)
            #expect(removeJSON["verified"] as? Bool == true)
            #expect(removeJSON["queue_count"] as? Int == 1)

            // 4. Idempotent queue remove when absent -> 0 patch calls, exit 0 noop
            CWMockURLProtocol.reset { req in
                #expect(req.url.path == "/v1/playlist/pull")
                return .response(status: 200, headers: [:], body: jsonData(["data": ["list": ["e1"], "sha": "sha-13"]]))
            }
            let noopRemove = await CLI.runAsync(["queue", "remove", "e3", "--format", "json"], dependencies: deps)
            #expect(noopRemove.exitCode == 0)
            let noopRemoveJSON = try parseJSONObject(noopRemove.output)
            #expect(noopRemoveJSON["status"] as? String == "noop")
            #expect(noopRemoveJSON["in_queue"] as? Bool == false)
            #expect(noopRemoveJSON["changed"] as? Bool == false)
            #expect(CWMockURLProtocol.recordedRequests().count == 1)
        }
    }

    @Test("queue mutation retries HTTP 409 / FIX / REJECT up to 3 attempts, rejects missing sha, mismatched ACK, unconfirmed read-back, and handles 401/429")
    func queueConflictRetriesAndFailureGuards() async throws {
        try await withSession { deps, _, _, _ in
            // 1. HTTP 409 on attempt 1 -> re-pulls sha-2 -> ACK on attempt 2
            let patchAttempt = CounterBox()
            let pullSeq = CounterBox()
            CWMockURLProtocol.reset { req in
                switch req.url.path {
                case "/v1/playlist/pull":
                    let n = pullSeq.next()
                    if n == 1 {
                        return .response(status: 200, headers: [:], body: jsonData(["data": ["list": ["e1"], "sha": "sha-1"]]))
                    }
                    if n == 2 {
                        return .response(status: 200, headers: [:], body: jsonData(["data": ["list": ["e1", "e9"], "sha": "sha-2"]]))
                    }
                    return .response(status: 200, headers: [:], body: jsonData(["data": ["list": ["e2", "e1", "e9"], "sha": "sha-3"]]))
                case "/v1/playlist/patch":
                    let a = patchAttempt.next()
                    let body = req.bodyJSON ?? [:]
                    if a == 1 {
                        #expect(body["base"] as? String == "sha-1")
                        return .response(status: 409, headers: [:], body: jsonData(["code": 409]))
                    }
                    #expect(body["base"] as? String == "sha-2")
                    let reqID = body["id"] as? String ?? ""
                    return .response(status: 200, headers: [:], body: jsonData(["data": ["kind": "ACK", "id": reqID, "sha": "sha-3"]]))
                default:
                    return .response(status: 404, headers: [:], body: Data())
                }
            }
            let retrySuccess = await CLI.runAsync(["queue", "add", "e2", "--format", "json"], dependencies: deps)
            #expect(retrySuccess.exitCode == 0)
            let retrySuccessJSON = try parseJSONObject(retrySuccess.output)
            #expect(retrySuccessJSON["attempts"] as? Int == 2)

            // 2. Exhausted FIX/REJECT/409 across 3 attempts -> PLAYLIST_CONFLICT exit 1
            let conflictPull = CounterBox()
            let conflictPatch = CounterBox()
            CWMockURLProtocol.reset { req in
                switch req.url.path {
                case "/v1/playlist/pull":
                    let n = conflictPull.next()
                    return .response(status: 200, headers: [:], body: jsonData(["data": ["list": ["e1"], "sha": "sha-c\(n)"]]))
                case "/v1/playlist/patch":
                    let a = conflictPatch.next()
                    if a == 1 {
                        return .response(status: 200, headers: [:], body: jsonData(["data": ["kind": "FIX"]]))
                    }
                    if a == 2 {
                        return .response(status: 200, headers: [:], body: jsonData(["data": ["kind": "REJECT"]]))
                    }
                    return .response(status: 409, headers: [:], body: jsonData(["code": 409]))
                default:
                    return .response(status: 404, headers: [:], body: Data())
                }
            }
            let exhausted = await CLI.runAsync(["queue", "add", "e2", "--format", "json"], dependencies: deps)
            #expect(exhausted.exitCode == 1)
            let exhaustedJSON = try parseJSONObject(exhausted.output)
            #expect(exhaustedJSON["code"] as? String == "PLAYLIST_CONFLICT")
            #expect(CWMockURLProtocol.recordedRequests().filter { $0.url.path == "/v1/playlist/patch" }.count == 3)

            // 3. Missing, empty, or whitespace-only sha in pull -> fails immediately with INVALID_RESPONSE_SHAPE and zero patch calls
            for badPullData in [
                ["list": ["e1"]] as [String: Any],
                ["list": ["e1"], "sha": ""],
                ["list": ["e1"], "sha": "   \t "],
            ] {
                let pullPayload = jsonData(["data": badPullData])
                CWMockURLProtocol.reset { req in
                    #expect(req.url.path == "/v1/playlist/pull")
                    return .response(status: 200, headers: [:], body: pullPayload)
                }
                let noSha = await CLI.runAsync(["queue", "add", "e2", "--format", "json"], dependencies: deps)
                #expect(noSha.exitCode == 1)
                let noShaJSON = try parseJSONObject(noSha.output)
                #expect(noShaJSON["code"] as? String == "INVALID_RESPONSE_SHAPE")
                #expect(CWMockURLProtocol.recordedRequests().filter { $0.url.path == "/v1/playlist/patch" }.isEmpty)
            }

            // 4. Multi-page pull sha drift retries cleanly on attempt 2; read-back sha drift fails with MUTATION_UNCONFIRMED
            let driftPull = CounterBox()
            CWMockURLProtocol.reset { req in
                switch req.url.path {
                case "/v1/playlist/pull":
                    let n = driftPull.next()
                    if n == 1 {
                        return .response(status: 200, headers: [:], body: jsonData([
                            "data": ["list": ["e1"], "sha": "sha-d1"],
                            "loadMoreKey": "c-d1",
                        ]))
                    }
                    if n == 2 {
                        return .response(status: 200, headers: [:], body: jsonData([
                            "data": ["list": ["e9"], "sha": "sha-d2"],
                        ]))
                    }
                    if n == 3 {
                        return .response(status: 200, headers: [:], body: jsonData([
                            "data": ["list": ["e1", "e9"], "sha": "sha-d3"],
                        ]))
                    }
                    return .response(status: 200, headers: [:], body: jsonData([
                        "data": ["list": ["e2", "e1", "e9"], "sha": "sha-d4"],
                    ]))
                case "/v1/playlist/patch":
                    let body = req.bodyJSON ?? [:]
                    #expect(body["base"] as? String == "sha-d3")
                    let reqID = body["id"] as? String ?? ""
                    return .response(status: 200, headers: [:], body: jsonData(["data": ["kind": "ACK", "id": reqID, "sha": "sha-d4"]]))
                default:
                    return .response(status: 404, headers: [:], body: Data())
                }
            }
            let driftRetry = await CLI.runAsync(["queue", "add", "e2", "--format", "json"], dependencies: deps)
            #expect(driftRetry.exitCode == 0)
            let driftRetryJSON = try parseJSONObject(driftRetry.output)
            #expect(driftRetryJSON["attempts"] as? Int == 2)

            let readbackDriftPull = CounterBox()
            CWMockURLProtocol.reset { req in
                switch req.url.path {
                case "/v1/playlist/pull":
                    let n = readbackDriftPull.next()
                    if n == 1 {
                        return .response(status: 200, headers: [:], body: jsonData(["data": ["list": ["e1"], "sha": "sha-rbd1"]]))
                    }
                    if n == 2 {
                        return .response(status: 200, headers: [:], body: jsonData([
                            "data": ["list": ["e2"], "sha": "sha-rbd2"],
                            "loadMoreKey": "c-rbd",
                        ]))
                    }
                    return .response(status: 200, headers: [:], body: jsonData(["data": ["list": ["e1"], "sha": "sha-rbd3"]]))
                case "/v1/playlist/patch":
                    let reqID = req.bodyJSON?["id"] as? String ?? ""
                    return .response(status: 200, headers: [:], body: jsonData(["data": ["kind": "ACK", "id": reqID, "sha": "sha-rbd2"]]))
                default:
                    return .response(status: 404, headers: [:], body: Data())
                }
            }
            let readbackDrifted = await CLI.runAsync(["queue", "add", "e2", "--format", "json"], dependencies: deps)
            #expect(readbackDrifted.exitCode == 1)
            let readbackDriftedJSON = try parseJSONObject(readbackDrifted.output)
            #expect(readbackDriftedJSON["code"] as? String == "MUTATION_UNCONFIRMED")

            // 5. Queue exceeding maxMutationPullPages (20 pages) -> CURSOR_ANOMALY with zero patch calls
            let maxPageCounter = CounterBox()
            CWMockURLProtocol.reset { req in
                #expect(req.url.path == "/v1/playlist/pull")
                let p = maxPageCounter.next()
                return .response(status: 200, headers: [:], body: jsonData([
                    "data": ["list": ["ep-p\(p)"], "sha": "sha-mp"],
                    "loadMoreKey": "cursor-\(p)",
                ]))
            }
            let tooManyPages = await CLI.runAsync(["queue", "add", "e2", "--format", "json"], dependencies: deps)
            #expect(tooManyPages.exitCode == 1)
            let tooManyPagesJSON = try parseJSONObject(tooManyPages.output)
            #expect(tooManyPagesJSON["code"] as? String == "CURSOR_ANOMALY")
            #expect(CWMockURLProtocol.recordedRequests().filter { $0.url.path == "/v1/playlist/patch" }.isEmpty)

            // 6. Mismatched ACK id or missing/empty/whitespace ACK sha -> INVALID_RESPONSE_SHAPE
            for ackMode in ["wrong-id", "missing-sha", "empty-sha", "blank-sha"] {
                CWMockURLProtocol.reset { req in
                    if req.url.path == "/v1/playlist/pull" {
                        return .response(status: 200, headers: [:], body: jsonData(["data": ["list": ["e1"], "sha": "sha-m1"]]))
                    }
                    let reqID = req.bodyJSON?["id"] as? String ?? ""
                    let dataObj: [String: Any]
                    switch ackMode {
                    case "wrong-id":
                        dataObj = ["kind": "ACK", "id": "WRONG-ID", "sha": "sha-m2"]
                    case "missing-sha":
                        dataObj = ["kind": "ACK", "id": reqID]
                    case "empty-sha":
                        dataObj = ["kind": "ACK", "id": reqID, "sha": ""]
                    default:
                        dataObj = ["kind": "ACK", "id": reqID, "sha": "   "]
                    }
                    return .response(status: 200, headers: [:], body: jsonData(["data": dataObj]))
                }
                let badAck = await CLI.runAsync(["queue", "add", "e2", "--format", "json"], dependencies: deps)
                #expect(badAck.exitCode == 1, "Expected exit 1 for ackMode=\(ackMode)")
                let badAckJSON = try parseJSONObject(badAck.output)
                #expect(badAckJSON["code"] as? String == "INVALID_RESPONSE_SHAPE")
            }

            // 7. HTTP 403 and challenge 1003 on playlist/patch short-circuit immediately without retry
            for (status, body, expectedCode) in [
                (403, ["code": 403] as [String: Any], "FORBIDDEN"),
                (400, ["code": 1003, "message": "slider required"], "CAPTCHA_OR_CHALLENGE"),
            ] {
                let errorPayload = jsonData(body)
                CWMockURLProtocol.reset { req in
                    if req.url.path == "/v1/playlist/pull" {
                        return .response(status: 200, headers: [:], body: jsonData(["data": ["list": ["e1"], "sha": "sha-term"]]))
                    }
                    return .response(status: status, headers: [:], body: errorPayload)
                }
                let blocked = await CLI.runAsync(["queue", "add", "e2", "--format", "json"], dependencies: deps)
                #expect(blocked.exitCode == 1)
                let blockedJSON = try parseJSONObject(blocked.output)
                #expect(blockedJSON["code"] as? String == expectedCode)
                #expect(CWMockURLProtocol.recordedRequests().filter { $0.url.path == "/v1/playlist/patch" }.count == 1)
            }

            // 8. Read-back mismatch after ACK -> MUTATION_UNCONFIRMED exit 1
            let mismatchPull = CounterBox()
            CWMockURLProtocol.reset { req in
                if req.url.path == "/v1/playlist/pull" {
                    _ = mismatchPull.next()
                    return .response(status: 200, headers: [:], body: jsonData(["data": ["list": ["e1"], "sha": "sha-rb"]]))
                }
                let reqID = req.bodyJSON?["id"] as? String ?? ""
                return .response(status: 200, headers: [:], body: jsonData(["data": ["kind": "ACK", "id": reqID, "sha": "sha-rb2"]]))
            }
            let unconfirmed = await CLI.runAsync(["queue", "add", "e2", "--format", "json"], dependencies: deps)
            #expect(unconfirmed.exitCode == 1)
            let unconfirmedJSON = try parseJSONObject(unconfirmed.output)
            #expect(unconfirmedJSON["code"] as? String == "MUTATION_UNCONFIRMED")

            // 6. Rate-limit 429 on patch is not retried as sha conflict
            CWMockURLProtocol.reset { req in
                if req.url.path == "/v1/playlist/pull" {
                    return .response(status: 200, headers: [:], body: jsonData(["data": ["list": ["e1"], "sha": "sha-429"]]))
                }
                return .response(status: 429, headers: ["Retry-After": "10"], body: jsonData(["code": 429]))
            }
            let rateLimited = await CLI.runAsync(["queue", "add", "e2", "--format", "json"], dependencies: deps)
            #expect(rateLimited.exitCode == 1)
            let rateLimitedJSON = try parseJSONObject(rateLimited.output)
            #expect(rateLimitedJSON["code"] as? String == "HTTP_FAILURE")
            #expect(CWMockURLProtocol.recordedRequests().filter { $0.url.path == "/v1/playlist/patch" }.count == 1)

            // 7. 401 on patch triggers single refresh and succeeds
            let refreshCounter = CounterBox()
            let pull401 = CounterBox()
            CWMockURLProtocol.reset { req in
                if req.url.path == "/app_auth_tokens.refresh" {
                    #expect(refreshCounter.next() == 1)
                    return .response(
                        status: 200,
                        headers: ["x-jike-access-token": "CW_ACCESS_2", "x-jike-refresh-token": "CW_REFRESH_2"],
                        body: jsonData(["success": true])
                    )
                }
                if req.url.path == "/v1/playlist/pull" {
                    let n = pull401.next()
                    if n == 1 {
                        return .response(status: 200, headers: [:], body: jsonData(["data": ["list": ["e1"], "sha": "sha-r1"]]))
                    }
                    return .response(status: 200, headers: [:], body: jsonData(["data": ["list": ["e2", "e1"], "sha": "sha-r2"]]))
                }
                if req.headers["x-jike-access-token"] == "CW_ACCESS_1" {
                    return .response(status: 401, headers: [:], body: jsonData(["code": 401]))
                }
                #expect(req.headers["x-jike-access-token"] == "CW_ACCESS_2")
                let reqID = req.bodyJSON?["id"] as? String ?? ""
                return .response(status: 200, headers: [:], body: jsonData(["data": ["kind": "ACK", "id": reqID, "sha": "sha-r2"]]))
            }
            let refreshedAdd = await CLI.runAsync(["queue", "add", "e2", "--format", "json"], dependencies: deps)
            #expect(refreshedAdd.exitCode == 0)
        }
    }

    @Test("progress set resolves pid, sends RFC 3339 Local-Time header, preserves 0, and rejects missing pid")
    func progressSetContract() async throws {
        try await withSession { deps, _, _, _ in
            CWMockURLProtocol.reset { req in
                switch req.url.path {
                case "/v1/episode/get":
                    let eid = URLComponents(url: req.url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "eid" })?.value
                    #expect(eid == "ep-9")
                    return .response(status: 200, headers: [:], body: jsonData([
                        "data": ["eid": "ep-9", "pid": "pod-9", "title": "Episode 9", "duration": 1200, "podcast": ["pid": "pod-9", "title": "Show 9"]],
                    ]))
                case "/v1/playback-progress/update":
                    let localTime = req.headers.first { $0.key.lowercased() == "local-time" }?.value
                    #expect(localTime != nil)
                    #expect(isRFC3339Timestamp(localTime ?? ""))
                    let data = req.bodyJSON?["data"] as? [[String: Any]] ?? []
                    #expect(data.count == 1)
                    #expect(data.first?["pid"] as? String == "pod-9")
                    #expect(data.first?["eid"] as? String == "ep-9")
                    #expect(data.first?["progress"] as? Int == 345)
                    let playedAt = data.first?["playedAt"] as? String ?? ""
                    #expect(isRFC3339Timestamp(playedAt))
                    return .response(status: 200, headers: [:], body: jsonData([:]))
                default:
                    return .response(status: 404, headers: [:], body: Data())
                }
            }

            let res = await CLI.runAsync(["progress", "set", "ep-9", "--seconds", "345", "--format", "json"], dependencies: deps)
            #expect(res.exitCode == 0)
            let obj = try parseJSONObject(res.output)
            #expect(obj["action"] as? String == "set")
            #expect(obj["eid"] as? String == "ep-9")
            #expect(obj["status"] as? String == "updated")
            #expect(obj["progress_seconds"] as? Int == 345)
            #expect(obj["duration_seconds"] as? Int == 1200)

            // Zero seconds preserved in both TOON and JSON
            CWMockURLProtocol.reset { req in
                switch req.url.path {
                case "/v1/episode/get":
                    return .response(status: 200, headers: [:], body: jsonData([
                        "data": ["eid": "ep-9", "pid": "pod-9", "title": "Episode 9", "duration": 1200],
                    ]))
                case "/v1/playback-progress/update":
                    let data = req.bodyJSON?["data"] as? [[String: Any]] ?? []
                    #expect(data.first?["progress"] as? Int == 0)
                    return .response(status: 200, headers: [:], body: jsonData([:]))
                default:
                    return .response(status: 404, headers: [:], body: Data())
                }
            }
            let zeroToon = await CLI.runAsync(["progress", "set", "ep-9", "--seconds", "0"], dependencies: deps)
            #expect(zeroToon.exitCode == 0)
            #expect(zeroToon.output.contains("progress_seconds: 0"))

            let zeroJSONRes = await CLI.runAsync(["progress", "set", "ep-9", "--seconds", "0", "--format", "json"], dependencies: deps)
            #expect(zeroJSONRes.exitCode == 0)
            let zeroJSON = try parseJSONObject(zeroJSONRes.output)
            #expect(zeroJSON["progress_seconds"] as? Int == 0)

            // Missing or whitespace-only pid on episode/get fails without posting playback-progress/update
            for badEpisode in [
                ["eid": "ep-no-pid", "title": "No PID"] as [String: Any],
                ["eid": "ep-no-pid", "pid": "   \t ", "title": "Blank PID"],
                ["eid": "ep-no-pid", "title": "Blank Nested PID", "podcast": ["pid": "   ", "title": "Show"]],
            ] {
                let episodePayload = jsonData(["data": badEpisode])
                CWMockURLProtocol.reset { req in
                    #expect(req.url.path == "/v1/episode/get")
                    return .response(status: 200, headers: [:], body: episodePayload)
                }
                let missingPid = await CLI.runAsync(["progress", "set", "ep-no-pid", "--seconds", "10", "--format", "json"], dependencies: deps)
                #expect(missingPid.exitCode == 1)
                let missingPidJSON = try parseJSONObject(missingPid.output)
                #expect(missingPidJSON["code"] as? String == "INVALID_RESPONSE_SHAPE")
                #expect(CWMockURLProtocol.recordedRequests().filter { $0.url.path == "/v1/playback-progress/update" }.isEmpty)
            }

            // 401 on playback-progress/update triggers single refresh and succeeds
            let progressRefreshCounter = CounterBox()
            CWMockURLProtocol.reset { req in
                if req.url.path == "/app_auth_tokens.refresh" {
                    #expect(progressRefreshCounter.next() == 1)
                    return .response(
                        status: 200,
                        headers: ["x-jike-access-token": "CW_PROG_A2", "x-jike-refresh-token": "CW_PROG_R2"],
                        body: jsonData(["success": true])
                    )
                }
                if req.url.path == "/v1/episode/get" {
                    return .response(status: 200, headers: [:], body: jsonData([
                        "data": ["eid": "ep-401", "pid": "pod-401", "duration": 900],
                    ]))
                }
                if req.headers["x-jike-access-token"] == "CW_ACCESS_1" {
                    return .response(status: 401, headers: [:], body: jsonData(["code": 401]))
                }
                #expect(req.headers["x-jike-access-token"] == "CW_PROG_A2")
                return .response(status: 200, headers: [:], body: jsonData([:]))
            }
            let refreshedProgress = await CLI.runAsync(["progress", "set", "ep-401", "--seconds", "55", "--format", "json"], dependencies: deps)
            #expect(refreshedProgress.exitCode == 0)

            // HTTP 403 and challenge 1003 halt immediately with single playback-progress/update call
            for (status, body, expectedCode) in [
                (403, ["code": 403] as [String: Any], "FORBIDDEN"),
                (400, ["code": 1003, "message": "slider required"], "CAPTCHA_OR_CHALLENGE"),
            ] {
                let errorPayload = jsonData(body)
                CWMockURLProtocol.reset { req in
                    if req.url.path == "/v1/episode/get" {
                        return .response(status: 200, headers: [:], body: jsonData([
                            "data": ["eid": "ep-term", "pid": "pod-term", "duration": 900],
                        ]))
                    }
                    return .response(status: status, headers: [:], body: errorPayload)
                }
                let blocked = await CLI.runAsync(["progress", "set", "ep-term", "--seconds", "10", "--format", "json"], dependencies: deps)
                #expect(blocked.exitCode == 1)
                let blockedJSON = try parseJSONObject(blocked.output)
                #expect(blockedJSON["code"] as? String == expectedCode)
                #expect(CWMockURLProtocol.recordedRequests().filter { $0.url.path == "/v1/playback-progress/update" }.count == 1)
            }
        }
    }

    @Test("Cloud-write CLI validation rejects illegal/sensitive arguments with exit 2 and zero network or Keychain calls")
    func strictValidationWithoutNetworkOrSecrets() async throws {
        // Help works synchronously with exit 0 and rejects malformed help args with exit 2
        for helpArgs in [
            ["queue", "add", "--help"],
            ["queue", "remove", "--help"],
            ["progress", "--help"],
            ["progress", "set", "--help"],
        ] {
            let res = CLI.run(helpArgs)
            #expect(res.exitCode == 0)
        }
        for badHelp in [
            ["queue", "add", "--help", "extra"],
            ["progress", "set", "--help", "extra"],
        ] {
            #expect(CLI.run(badHelp).exitCode == 2)
        }

        try await withSession(seeded: false) { deps, secItem, _, _ in
            CWMockURLProtocol.reset { _ in
                Issue.record("Validation failure must make zero network calls")
                return .response(status: 500, headers: [:], body: Data())
            }

            let secret = "SECRET_VAL_XYZ_777"
            let invalidCases: [[String]] = [
                ["queue"],
                ["queue", "add"],
                ["queue", "remove"],
                ["queue", "add", "ep1", "extra"],
                ["queue", "add", "-bad"],
                ["queue", "add", "ep?foo=bar"],
                ["queue", "add", "ep/1"],
                ["queue", "add", "ep 1"],
                ["queue", "add", "--access-token", secret],
                ["queue", "remove", "--phone", secret],
                ["queue", "unknown", "ep1"],
                ["progress"],
                ["progress", "set"],
                ["progress", "set", "ep1"],
                ["progress", "set", "--seconds", "10"],
                ["progress", "set", "ep1", "--seconds", "-1"],
                ["progress", "set", "ep1", "--seconds", "+10"],
                ["progress", "set", "ep1", "--seconds", "10.5"],
                ["progress", "set", "ep1", "--seconds", "1e3"],
                ["progress", "set", "ep1", "--seconds", "abc"],
                ["progress", "set", "ep1", "--seconds", "999999999999999999999"],
                ["progress", "set", "ep1", "--seconds", "10", "--seconds", "20"],
                ["progress", "set", "ep1", "--seconds", "10", "extra"],
                ["progress", "set", "ep?x=1", "--seconds", "10"],
                ["progress", "set", "ep1", "--seconds", "10", "--token", secret],
                ["progress", "set", "ep1", "--unknown", secret],
            ]

            // Fail closed if Keychain were touched during argument validation.
            secItem.forcedReadStatus = errSecInteractionNotAllowed

            for args in invalidCases {
                let res = await CLI.runAsync(args + ["--format", "json"], dependencies: deps)
                #expect(res.exitCode == 2, "Expected exit 2 for \(args)")
                #expect(!res.output.contains(secret), "Must never echo secret for \(args)")
                let obj = try parseJSONObject(res.output)
                #expect(obj["code"] as? String == "VALIDATION_ERROR")
            }

            #expect(CWMockURLProtocol.recordedRequests().isEmpty)
            secItem.forcedReadStatus = nil

            // Unauthenticated mutations fail with NOT_LOGGED_IN (exit 1) and zero network calls
            for unauthArgs in [["queue", "add", "ep1"], ["queue", "remove", "ep1"], ["progress", "set", "ep1", "--seconds", "10"]] {
                let res = await CLI.runAsync(unauthArgs + ["--format", "json"], dependencies: deps)
                #expect(res.exitCode == 1)
                let obj = try parseJSONObject(res.output)
                #expect(obj["code"] as? String == "NOT_LOGGED_IN")
            }
            #expect(CWMockURLProtocol.recordedRequests().isEmpty)
        }
    }
}
