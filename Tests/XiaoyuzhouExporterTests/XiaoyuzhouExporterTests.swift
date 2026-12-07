import Darwin
import Foundation
import Security
import Testing
@testable import XiaoyuzhouExporterCore

@Suite(.serialized)
struct XiaoyuzhouExporterTests {

    // MARK: - 1. Network Policy & Transport Boundary (SCR-371 Spec: Auth/Read Allowlist, No Proxy/Redirect)

    @Test("NetworkPolicy allows only fixed Xiaoyuzhou HTTPS POST endpoints and rejects retired login routes and writes")
    func networkPolicyAllowlistAndRejections() throws {
        for op in AllowedOperation.allCases {
            var req = URLRequest(url: op.url)
            req.httpMethod = "POST"
            try NetworkPolicy.validate(request: req, operation: op)
            let resolved = try NetworkPolicy.resolveOperation(url: op.url, method: "POST")
            #expect(resolved == op)
        }

        let forbiddenEndpoints = [
            "https://podcaster-api.xiaoyuzhoufm.com/v1/auth/send-code",
            "https://podcaster-api.xiaoyuzhoufm.com/v1/auth/login-with-sms",
            "https://api.xiaoyuzhoufm.com/v1/subscription/update",
            "https://api.xiaoyuzhoufm.com/v1/subscription-star/update",
            "https://api.xiaoyuzhoufm.com/v1/favorite/update",
            "https://api.xiaoyuzhoufm.com/v1/comment/collect/create",
            "https://api.xiaoyuzhoufm.com/v1/comment/collect/remove",
            "https://api.xiaoyuzhoufm.com/v1/episode-played/create",
            "https://api.xiaoyuzhoufm.com/v1/playback-progress/update",
            "https://evil.example/v1/subscription/list",
            "http://api.xiaoyuzhoufm.com/v1/subscription/list",
            "https://api.xiaoyuzhoufm.com:8443/v1/subscription/list",
            "https://api.xiaoyuzhoufm.com/v1/subscription/list?extra=1",
            "https://user:pass@api.xiaoyuzhoufm.com/v1/subscription/list",
        ]
        for raw in forbiddenEndpoints {
            let url = URL(string: raw)!
            #expect(throws: ExporterError.self) {
                _ = try NetworkPolicy.resolveOperation(url: url, method: "POST")
            }
        }

        // Non-POST methods rejected.
        #expect(throws: ExporterError.self) {
            _ = try NetworkPolicy.resolveOperation(
                url: URL(string: "https://api.xiaoyuzhoufm.com/v1/subscription/list")!,
                method: "GET"
            )
        }
    }

    @Test("URLSessionTransport disables proxies/cookies and blocks HTTP redirects")
    func urlSessionTransportBlocksProxiesAndRedirects() async throws {
        let transport = URLSessionTransport(protocolClasses: [MockURLProtocol.self])
        #expect(transport.configuration.connectionProxyDictionary as? [String: AnyHashable] == [:])
        #expect(transport.configuration.httpCookieStorage == nil)
        #expect(transport.configuration.httpShouldSetCookies == false)
        #expect(transport.configuration.urlCache == nil)

        MockURLProtocol.reset { _ in
            .redirect(status: 302, location: "https://evil.example/steal-token")
        }

        do {
            _ = try await transport.send(
                operation: .subscriptions,
                headers: ["x-jike-access-token": "PLACEHOLDER_TOKEN"],
                body: jsonData([:])
            )
            Issue.record("Expected redirect to be rejected")
        } catch let err as ExporterError {
            #expect(err.code == "redirect_rejected")
        }

        // Only the original allowlisted URL was touched; never followed redirect target.
        let recorded = MockURLProtocol.recordedRequests()
        #expect(recorded.count == 1)
        #expect(recorded[0].url.host == "api.xiaoyuzhoufm.com")
    }

    // MARK: - 2. Interactive Login, Keychain Storage, Restart Reuse, Refresh, Error Paths (SCR-371 Spec)

    @Test("Explicit login sends SMS, uses hidden input, stores non-synchronizable Keychain item, and restart reuses without SMS")
    func loginThenRestartReuseWithoutSMS() async throws {
        let secClient = FakeSecItemClient()
        let store = KeychainCredentialStore(operations: secClient)
        let transport = URLSessionTransport(protocolClasses: [MockURLProtocol.self])

        let placeholderPhone = "2025550142"
        let placeholderCode = "654321"
        let placeholderAccess = "PLACEHOLDER_ACCESS_INITIAL_SECRET"
        let placeholderRefresh = "PLACEHOLDER_REFRESH_INITIAL_SECRET"

        MockURLProtocol.reset { req in
            if req.url == AllowedOperation.sendCode.url {
                return .response(status: 200, headers: [:], body: jsonData(["code": 200, "msg": "OK"]))
            }
            return .response(
                status: 200,
                headers: [
                    "x-jike-access-token": placeholderAccess,
                    "x-jike-refresh-token": placeholderRefresh,
                ],
                body: jsonData(["data": ["user": ["uid": "uid123", "nickname": "TestUser"]]])
            )
        }

        let loginIO = FakeTerminalIO(visibleInputs: [placeholderPhone], hiddenInputs: [placeholderCode])
        let loginCLI = ExporterCLI(io: loginIO, transport: transport, credentialStore: store)
        let loginExit = await loginCLI.run(arguments: ["xyz-export", "login", "--area-code", "+1"])
        #expect(loginExit == 0)
        #expect(loginIO.hiddenPromptsCount == 1)

        // ultrazg/xyz#31 documents the App request contract independently of the allowlist.
        let requests = MockURLProtocol.recordedRequests()
        #expect(requests.map(\.url.absoluteString) == [
            "https://api.xiaoyuzhoufm.com/v1/auth/sendCode",
            "https://api.xiaoyuzhoufm.com/v1/auth/loginOrSignUpWithSMS",
        ])
        #expect(requests.map(\.method) == ["POST", "POST"])
        let phoneFields = ["mobilePhoneNumber": placeholderPhone, "areaCode": "+1"]
        let loginFields = phoneFields.merging(["verifyCode": placeholderCode]) { _, code in code }
        #expect(requests.map { $0.bodyJSON as? [String: String] } == [phoneFields, loginFields])
        for request in requests {
            let headers = Dictionary(uniqueKeysWithValues: request.headers.map { ($0.key.lowercased(), $0.value) })
            #expect(headers["bundleid"] == "app.podcast.cosmos")
            #expect(headers["os"] == "ios")
            #expect(headers["user-agent"]?.hasPrefix("Xiaoyuzhou/") == true)
            #expect(headers["content-type"] == "application/json")
            for disallowed in ["origin", "referer", "x-jike-access-token", "x-jike-refresh-token", "x-jike-device-id"] {
                #expect(headers[disallowed] == nil)
            }
        }

        let added = try #require(secClient.lastAddedAttributes)
        #expect((added[kSecAttrSynchronizable as String] as? Bool) == false)
        #expect((added[kSecAttrAccessible as String] as? String) == (kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String))
        let storedRaw = try #require(secClient.rawStoredData())
        let storedString = String(data: storedRaw, encoding: .utf8)!
        #expect(!storedString.contains(placeholderPhone))
        #expect(!storedString.contains(placeholderCode))
        #expect(storedString.contains(placeholderAccess))
        #expect(storedString.contains(placeholderRefresh))

        for value in [placeholderAccess, placeholderRefresh, placeholderPhone, placeholderCode] {
            #expect(!loginIO.stdoutText.contains(value))
            #expect(!loginIO.stderrText.contains(value))
        }

        MockURLProtocol.reset { _ in
            .response(status: 200, headers: [:], body: jsonData(["data": []]))
        }

        let outDir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: outDir) }
        let outFile = outDir.appendingPathComponent("reused-export.json")

        let exportIO = FakeTerminalIO()
        let restartedCLI = ExporterCLI(io: exportIO, transport: transport, credentialStore: store)
        let exportExit = await restartedCLI.run(arguments: ["xyz-export", "export", "--output", outFile.path])
        #expect(exportExit == 0)
        let exportRequests = MockURLProtocol.recordedRequests()
        #expect(exportRequests.map(\.url) == [
            AllowedOperation.subscriptions.url,
            AllowedOperation.favoriteEpisodes.url,
            AllowedOperation.favoriteComments.url,
            AllowedOperation.playHistory.url,
        ])
        #expect(exportRequests.allSatisfy { $0.headers["x-jike-access-token"] == placeholderAccess })
        #expect(!exportIO.stdoutText.contains(placeholderAccess))
        #expect(!exportIO.stdoutText.contains(placeholderRefresh))
    }

    @Test("Xiaoyuzhou SMS slider response stops login and directs the user to the official app", arguments: [true, false])
    func smsSliderStopsWithAppInstructions(includeMessage: Bool) async throws {
        let store = KeychainCredentialStore(operations: FakeSecItemClient())
        let transport = URLSessionTransport(protocolClasses: [MockURLProtocol.self])
        let io = FakeTerminalIO(visibleInputs: ["2025550142"])
        let cli = ExporterCLI(io: io, transport: transport, credentialStore: store)

        // ultrazg/xyz#32 observed HTTP 400/code 1003; guidance must not depend on the accompanying message.
        var response: [String: Any] = ["code": 1003]
        if includeMessage { response["message"] = "empty captchaVerifyParam" }
        let body = jsonData(response)
        MockURLProtocol.reset { _ in .response(status: 400, headers: [:], body: body) }

        let status = await cli.run(arguments: ["xyz-export", "login", "--area-code", "+1"])
        #expect(status == 1)
        #expect(MockURLProtocol.recordedRequests().map(\.url) == [AllowedOperation.sendCode.url])
        #expect(io.hiddenPromptsCount == 0)
        #expect(io.stdoutText.isEmpty)
        #expect(io.stderrText.contains("Complete the slider in the Xiaoyuzhou app"))
        #expect(io.stderrText.contains("xyz-export login --use-app-code"))
        #expect(!io.stderrText.contains("empty captchaVerifyParam"))
        #expect(try store.load() == nil)
    }

    @Test("Login with an official-app SMS code submits only verification and saves a complete session")
    func loginWithAppCodeDoesNotRequestSMS() async throws {
        let store = KeychainCredentialStore(operations: FakeSecItemClient())
        let transport = URLSessionTransport(protocolClasses: [MockURLProtocol.self])
        let io = FakeTerminalIO(visibleInputs: ["2025550142"], hiddenInputs: ["654321"])
        let cli = ExporterCLI(io: io, transport: transport, credentialStore: store)

        // ultrazg/xyz#31 verified that an App-issued SMS code returns both tokens in response headers.
        MockURLProtocol.reset { _ in
            .response(status: 200, headers: [
                "X-Jike-Access-Token": "OFFLINE_ACCESS",
                "X-Jike-Refresh-Token": "OFFLINE_REFRESH",
            ], body: jsonData(["data": ["user": ["uid": "u1"]]]))
        }

        let status = await cli.run(arguments: ["xyz-export", "login", "--use-app-code", "--area-code", "+1"])
        #expect(status == 0)
        #expect(io.hiddenPromptsCount == 1)
        #expect(!io.stderrText.contains("SMS verification code requested"))
        #expect(MockURLProtocol.recordedRequests().map(\.url) == [AllowedOperation.loginWithSMS.url])
        let saved = try #require(try store.load())
        #expect(saved.accessToken == "OFFLINE_ACCESS")
        #expect(saved.refreshToken == "OFFLINE_REFRESH")
    }

    @Test("Login stops on wrong SMS verification code or Keychain save failure without saving or claiming success")
    func loginStopsOnWrongCodeAndKeychainSaveFailure() async throws {
        let secClient = FakeSecItemClient()
        let store = KeychainCredentialStore(operations: secClient)
        let transport = URLSessionTransport(protocolClasses: [MockURLProtocol.self])

        MockURLProtocol.reset { _ in
            .response(status: 400, headers: [:], body: jsonData(["message": "验证码错误"]))
        }
        let wrongIO = FakeTerminalIO(visibleInputs: ["2025550142"], hiddenInputs: ["000000"])
        let cli = ExporterCLI(io: wrongIO, transport: transport, credentialStore: store)
        let wrongExit = await cli.run(arguments: ["xyz-export", "login", "--use-app-code", "--area-code", "+1"])
        #expect(wrongExit == 1)
        #expect(MockURLProtocol.recordedRequests().map(\.url) == [AllowedOperation.loginWithSMS.url])
        #expect(try store.load() == nil)
        #expect(wrongIO.stdoutText.isEmpty)

        secClient.forcedSaveStatus = errSecIO
        MockURLProtocol.reset { req in
            if req.url == AllowedOperation.sendCode.url {
                return .response(status: 200, headers: [:], body: jsonData(["code": 200]))
            }
            return .response(
                status: 200,
                headers: [
                    "x-jike-access-token": "PLACEHOLDER_ACC",
                    "x-jike-refresh-token": "PLACEHOLDER_REF",
                ],
                body: jsonData(["data": ["user": ["uid": "u1"]]])
            )
        }
        let saveFailIO = FakeTerminalIO(visibleInputs: ["2025550142"], hiddenInputs: ["123456"])
        let saveFailCLI = ExporterCLI(io: saveFailIO, transport: transport, credentialStore: store)
        let saveFailExit = await saveFailCLI.run(arguments: ["xyz-export", "login", "--area-code", "+1"])
        #expect(saveFailExit != 0)
        #expect(saveFailIO.stdoutText.isEmpty)
        #expect(saveFailIO.stderrText.contains("credential_save_failed"))
    }

    @Test("Export refreshes once on 401, atomically replaces full credentials, and stops on 403/challenge/refresh-failure/unreadable-keychain")
    func refreshOnceAndStopBoundaries() async throws {
        let secClient = FakeSecItemClient()
        let store = KeychainCredentialStore(operations: secClient)
        let transport = URLSessionTransport(protocolClasses: [MockURLProtocol.self])

        try store.save(StoredCredentials(
            accessToken: "OLD_ACCESS_SECRET",
            refreshToken: "OLD_REFRESH_SECRET",
            deviceId: "DEV-1",
            savedAt: "2026-12-07T00:00:00Z"
        ))

        // Case A: First read returns 401 -> refresh once -> atomic replace -> retry read once -> succeeds.
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            var value = 0
            func next() -> Int {
                lock.lock()
                defer { lock.unlock() }
                value += 1
                return value
            }
        }
        let subCounter = Counter()
        MockURLProtocol.reset { req in
            if req.url.path == "/v1/subscription/list" {
                let callNum = subCounter.next()
                if callNum == 1 {
                    #expect(req.headers["x-jike-access-token"] == "OLD_ACCESS_SECRET")
                    return .response(status: 401, headers: [:], body: jsonData(["code": 401]))
                }
                #expect(req.headers["x-jike-access-token"] == "NEW_ACCESS_SECRET")
                return .response(status: 200, headers: [:], body: jsonData(["data": []]))
            }
            if req.url.path == "/app_auth_tokens.refresh" {
                #expect(req.headers["x-jike-access-token"] == "OLD_ACCESS_SECRET")
                #expect(req.headers["x-jike-refresh-token"] == "OLD_REFRESH_SECRET")
                return .response(
                    status: 200,
                    headers: [:],
                    body: jsonData([
                        "success": true,
                        "x-jike-access-token": "NEW_ACCESS_SECRET",
                        "x-jike-refresh-token": "NEW_REFRESH_SECRET",
                    ])
                )
            }
            return .response(status: 200, headers: [:], body: jsonData(["data": []]))
        }

        let outDir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: outDir) }
        let outFile = outDir.appendingPathComponent("refreshed.json")

        let io = FakeTerminalIO()
        let cli = ExporterCLI(io: io, transport: transport, credentialStore: store)
        let exitCode = await cli.run(arguments: ["xyz-export", "export", "--output", outFile.path])
        #expect(exitCode == 0)
        let updated = try #require(try store.load())
        #expect(updated.accessToken == "NEW_ACCESS_SECRET")
        #expect(updated.refreshToken == "NEW_REFRESH_SECRET")
        let refreshCalls = MockURLProtocol.recordedRequests().filter { $0.url.path == "/app_auth_tokens.refresh" }
        #expect(refreshCalls.count == 1)

        // Case B: 403 Forbidden stops immediately without refresh or SMS.
        MockURLProtocol.reset { _ in
            .response(status: 403, headers: [:], body: jsonData(["code": 403, "msg": "forbidden"]))
        }
        let forbiddenOut = outDir.appendingPathComponent("forbidden.json")
        let forbiddenIO = FakeTerminalIO()
        let forbiddenCLI = ExporterCLI(io: forbiddenIO, transport: transport, credentialStore: store)
        let forbiddenExit = await forbiddenCLI.run(arguments: ["xyz-export", "export", "--output", forbiddenOut.path])
        #expect(forbiddenExit != 0)
        #expect(!FileManager.default.fileExists(atPath: forbiddenOut.path))
        let forbiddenPaths = Set(MockURLProtocol.recordedRequests().map(\.url))
        #expect(forbiddenPaths.isDisjoint(with: [AllowedOperation.refreshToken.url, AllowedOperation.sendCode.url]))
        #expect(forbiddenIO.stderrText.contains("forbidden"))

        // Case C: Captcha/challenge response stops immediately without refresh or SMS.
        MockURLProtocol.reset { _ in
            .response(status: 429, headers: [:], body: jsonData(["error": "captcha_required", "message": "slider challenge"]))
        }
        let challengeOut = outDir.appendingPathComponent("challenge.json")
        let challengeIO = FakeTerminalIO()
        let challengeCLI = ExporterCLI(io: challengeIO, transport: transport, credentialStore: store)
        let challengeExit = await challengeCLI.run(arguments: ["xyz-export", "export", "--output", challengeOut.path])
        #expect(challengeExit != 0)
        #expect(challengeIO.stderrText.contains("verification challenge required"))

        // Case D: Refresh fails on 401 -> stops without second refresh or SMS.
        MockURLProtocol.reset { req in
            if req.url.path == "/app_auth_tokens.refresh" {
                return .response(status: 401, headers: [:], body: jsonData(["success": false]))
            }
            return .response(status: 401, headers: [:], body: jsonData(["code": 401]))
        }
        let refreshFailOut = outDir.appendingPathComponent("refresh-fail.json")
        let refreshFailCLI = ExporterCLI(io: FakeTerminalIO(), transport: transport, credentialStore: store)
        let refreshFailExit = await refreshFailCLI.run(arguments: ["xyz-export", "export", "--output", refreshFailOut.path])
        #expect(refreshFailExit != 0)
        #expect(!MockURLProtocol.recordedRequests().contains { $0.url == AllowedOperation.sendCode.url })

        // Case E: Unreadable corrupt Keychain item stops before any network request.
        secClient.seedRawData(Data("not-json".utf8))
        MockURLProtocol.reset { _ in
            Issue.record("No network request should happen when Keychain item is unreadable")
            return .response(status: 500, headers: [:], body: Data())
        }
        let corruptOut = outDir.appendingPathComponent("corrupt.json")
        let corruptIO = FakeTerminalIO()
        let corruptCLI = ExporterCLI(io: corruptIO, transport: transport, credentialStore: store)
        let corruptExit = await corruptCLI.run(arguments: ["xyz-export", "export", "--output", corruptOut.path])
        #expect(corruptExit != 0)
        #expect(corruptIO.stderrText.contains("credential_unreadable"))
        #expect(MockURLProtocol.recordedRequests().isEmpty)
    }

    // MARK: - 3. Multi-page Export, Single-request Boundary, Zero vs Missing vs Null vs Unreturned, Atomic Output (SCR-371 Spec)

    @Test("Full export covers page 2, single-request boundary, duplicate history, <=20 progress batching, zero vs missing vs null vs unreturned, and private atomic JSON")
    func fullExportWithExactFieldStatesAndBoundaries() async throws {
        let secClient = FakeSecItemClient()
        let store = KeychainCredentialStore(operations: secClient)
        try store.save(StoredCredentials(
            accessToken: "EXPORT_ACCESS_SECRET",
            refreshToken: "EXPORT_REFRESH_SECRET",
            deviceId: "DEV-EXPORT",
            savedAt: "2026-12-07T00:00:00Z"
        ))
        let transport = URLSessionTransport(protocolClasses: [MockURLProtocol.self])

        // Build 22 unique history episodes (+1 duplicate = 23 rows) so progress queries 2 batches (20 + 2).
        var historyPage1Entries: [[String: Any]] = []
        for idx in 1...20 {
            historyPage1Entries.append([
                "episode": [
                    "eid": String(format: "651f519619dde7bf6a08%04x", idx),
                    "pid": "61791d921989541784257779",
                    "title": "Episode \(idx)",
                    "duration": idx == 2 ? 0 : 1200 + idx,
                    "isFinished": idx == 1,
                    "pubDate": "2024-01-01T00:00:00.000Z",
                    "podcast": [
                        "pid": "61791d921989541784257779",
                        "title": "Show Alpha",
                    ],
                    "enclosure": ["url": "https://media.xyzcdn.net/should-not-leak.m4a"],
                ],
                "recentAudiences": [["uid": "audience-should-not-leak"]],
            ])
        }
        let historyPage2Entries: [[String: Any]] = [
            // Row 21: new eid 21, missing duration & isFinished
            [
                "episode": [
                    "eid": "651f519619dde7bf6a080015",
                    "pid": "61791d921989541784257779",
                    "title": "Episode 21",
                    "podcast": ["pid": "61791d921989541784257779", "title": "Show Alpha"],
                ]
            ],
            // Row 22: new eid 22, explicit null duration
            [
                "episode": [
                    "eid": "651f519619dde7bf6a080016",
                    "pid": "61791d921989541784257779",
                    "title": "Episode 22",
                    "duration": NSNull(),
                    "isFinished": false,
                    "podcast": ["pid": "61791d921989541784257779", "title": "Show Alpha"],
                ]
            ],
            // Row 23: duplicate of eid 1
            [
                "episode": [
                    "eid": "651f519619dde7bf6a080001",
                    "pid": "61791d921989541784257779",
                    "title": "Episode 1",
                    "duration": 1201,
                    "isFinished": true,
                    "podcast": ["pid": "61791d921989541784257779", "title": "Show Alpha"],
                ]
            ],
        ]
        let historyPage1Body = jsonData([
            "data": historyPage1Entries,
            "loadMoreKey": "history-cursor-2",
        ])
        let historyPage2Body = jsonData([
            "data": historyPage2Entries,
        ])

        final class BatchSizeCollector: @unchecked Sendable {
            private let lock = NSLock()
            private var sizes: [Int] = []
            func append(_ n: Int) {
                lock.lock()
                sizes.append(n)
                lock.unlock()
            }
            func all() -> [Int] {
                lock.lock()
                defer { lock.unlock() }
                return sizes
            }
        }
        let progressBatchSizes = BatchSizeCollector()
        MockURLProtocol.reset { req in
            switch req.url.path {
            case "/v1/subscription/list":
                if let lmk = req.bodyJSON?["loadMoreKey"] as? [String: Any], (lmk["skip"] as? Int) == 1 {
                    return .response(status: 200, headers: [:], body: jsonData([
                        "data": [[
                            "pid": "sub-pid-2",
                            "title": "Podcast Two",
                            "author": NSNull(),
                            // subscriptionStar omitted -> missing
                        ]],
                    ]))
                }
                return .response(status: 200, headers: [:], body: jsonData([
                    "data": [[
                        "pid": "sub-pid-1",
                        "title": "Podcast One",
                        "author": "Host One",
                        "subscriptionStar": true,
                    ]],
                    "loadMoreKey": ["skip": 1],
                ]))

            case "/v1/favorite/list":
                return .response(status: 200, headers: [:], body: jsonData([
                    "data": [[
                        "eid": "fav-eid-1",
                        "pid": "fav-pid-1",
                        "title": "Fav Ep 1",
                        "enclosure": ["url": "https://media.xyzcdn.net/fav.m4a"],
                    ]],
                ]))

            case "/v1/comment/collect/list":
                if (req.bodyJSON?["loadMoreKey"] as? String) == "comment-cursor-2" {
                    return .response(status: 200, headers: [:], body: jsonData([
                        "data": [[
                            "id": "comment-2",
                            "collectedAt": "2024-06-03T10:00:00.000Z",
                            "text": "Second page comment",
                            "episode": ["eid": "ep-c2"],
                            "author": ["uid": "secret-author-uid", "nickname": "CommentAuthorLeak"],
                        ]],
                    ]))
                }
                return .response(status: 200, headers: [:], body: jsonData([
                    "data": [[
                        "id": "comment-1",
                        "collectedAt": "2024-06-04T10:00:00.000Z",
                        "text": "First page comment",
                        "episode": ["eid": "ep-c1"],
                        "author": ["uid": "secret-author-uid", "nickname": "CommentAuthorLeak"],
                    ]],
                    "loadMoreKey": "comment-cursor-2",
                ]))

            case "/v1/episode-played/list-history":
                if (req.bodyJSON?["loadMoreKey"] as? String) == "history-cursor-2" {
                    return .response(status: 200, headers: [:], body: historyPage2Body)
                }
                return .response(status: 200, headers: [:], body: historyPage1Body)

            case "/v1/playback-progress/list":
                let eids = (req.bodyJSON?["eids"] as? [String]) ?? []
                progressBatchSizes.append(eids.count)
                #expect(eids.count <= 20)
                if eids.count == 20 {
                    // Batch 1: eid 1 -> real 0s; eid 2 -> missing progress; eid 3 -> explicit null; eid 4..19 -> 120s; eid 20 -> NOT RETURNED.
                    var rows: [[String: Any]] = []
                    for (offset, eid) in eids.enumerated() {
                        let num = offset + 1
                        if num == 1 {
                            rows.append([
                                "eid": eid,
                                "pid": "61791d921989541784257779",
                                "progress": 0,
                                "playedAt": "2024-06-01T00:00:00.000Z",
                            ])
                        } else if num == 2 {
                            rows.append([
                                "eid": eid,
                                "pid": "61791d921989541784257779",
                                // progress missing
                                "playedAt": "2024-06-01T01:00:00.000Z",
                            ])
                        } else if num == 3 {
                            rows.append([
                                "eid": eid,
                                "pid": "61791d921989541784257779",
                                "progress": NSNull(),
                                "playedAt": NSNull(),
                            ])
                        } else if num < 20 {
                            rows.append([
                                "eid": eid,
                                "pid": "61791d921989541784257779",
                                "progress": 120,
                                "playedAt": "2024-06-01T02:00:00.000Z",
                            ])
                        }
                        // num == 20 intentionally omitted -> not_returned!
                    }
                    return .response(status: 200, headers: [:], body: jsonData(["data": rows]))
                } else {
                    // Batch 2 (2 eids): return both.
                    let rows: [[String: Any]] = eids.map { eid in
                        [
                            "eid": eid,
                            "pid": "61791d921989541784257779",
                            "progress": 45,
                            "playedAt": "2024-06-02T00:00:00.000Z",
                        ]
                    }
                    return .response(status: 200, headers: [:], body: jsonData(["data": rows]))
                }

            default:
                return .response(status: 404, headers: [:], body: Data())
            }
        }

        let outDir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: outDir) }
        let outFile = outDir.appendingPathComponent("personal-export.json")

        let io = FakeTerminalIO()
        let cli = ExporterCLI(io: io, transport: transport, credentialStore: store)
        let exitCode = await cli.run(arguments: ["xyz-export", "export", "--output", outFile.path])
        #expect(exitCode == 0)

        // Verify private file permissions (0600) and no overwrite on second run.
        let attrs = try FileManager.default.attributesOfItem(atPath: outFile.path)
        let posix = (attrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(posix == 0o600)

        let secondRunExit = await cli.run(arguments: ["xyz-export", "export", "--output", outFile.path])
        #expect(secondRunExit != 0)

        // Inspect written JSON strictly.
        let rawText = try String(contentsOf: outFile, encoding: .utf8)
        #expect(!rawText.contains("EXPORT_ACCESS_SECRET"))
        #expect(!rawText.contains("EXPORT_REFRESH_SECRET"))
        #expect(!rawText.contains("CommentAuthorLeak"))
        #expect(!rawText.contains("secret-author-uid"))
        #expect(!rawText.contains("should-not-leak.m4a"))
        #expect(!rawText.contains("audience-should-not-leak"))
        #expect(!rawText.contains("pubDate"))
        #expect(!rawText.contains("history-cursor-2"))

        let doc = try JSONDecoder().decode(ExportDocument.self, from: Data(rawText.utf8))
        #expect(doc.schemaVersion == "1.0.0")
        #expect(doc.status.complete == true)
        #expect(doc.status.incomplete == false)
        #expect(doc.exporter.fullBackupClaimed == false)

        // Subscriptions: page 2 read, starred present vs omitted.
        #expect(doc.metadata.sources.subscriptions.pagesSucceeded == 2)
        #expect(doc.metadata.sources.subscriptions.stopReason == .exhausted)
        #expect(doc.records.subscriptions.count == 2)
        #expect(doc.records.subscriptions[0].starred == true)
        #expect(doc.records.subscriptions[1].starred == nil)
        #expect(doc.records.subscriptions[1].fieldStates.author == .explicitNull)
        #expect(doc.records.subscriptions[1].fieldStates.starred == .missing)

        // Favorite episodes: single request unknown boundary.
        #expect(doc.metadata.sources.favoriteEpisodes.pagesSucceeded == 1)
        #expect(doc.metadata.sources.favoriteEpisodes.hasMore == nil)
        #expect(doc.metadata.sources.favoriteEpisodes.hasMoreState == .unknown)
        #expect(doc.metadata.sources.favoriteEpisodes.stopReason == .singleRequestBoundaryUnknown)
        #expect(doc.records.favoriteEpisodes.count == 1)

        // Favorite comments: page 2 read, no author profile.
        #expect(doc.metadata.sources.favoriteComments.pagesSucceeded == 2)
        #expect(doc.metadata.sources.favoriteComments.stopReason == .exhausted)
        #expect(doc.records.favoriteComments.count == 2)

        // Play history: 23 rows preserving order and duplicate marker.
        #expect(doc.metadata.sources.playHistory.pagesSucceeded == 2)
        #expect(doc.records.playHistory.count == 23)
        #expect(doc.records.playHistory[0].sourceIndex == 1)
        #expect(doc.records.playHistory[0].isDuplicateEpisode == false)
        #expect(doc.records.playHistory[1].durationSeconds == 0)
        #expect(doc.records.playHistory[1].fieldStates.durationSeconds == .present)
        #expect(doc.records.playHistory[20].fieldStates.durationSeconds == .missing)
        #expect(doc.records.playHistory[21].fieldStates.durationSeconds == .explicitNull)
        #expect(doc.records.playHistory[22].sourceIndex == 23)
        #expect(doc.records.playHistory[22].isDuplicateEpisode == true)
        #expect(doc.records.playHistory[22].occurrenceIndex == 2)

        // Episode progress: 22 unique eids batched [20, 2], distinguishing 0s, missing, null, not_returned.
        #expect(progressBatchSizes.all() == [20, 2])
        #expect(doc.metadata.sources.episodeProgress.requestsAttempted == 2)
        #expect(doc.metadata.sources.episodeProgress.requestsSucceeded == 2)
        #expect(doc.metadata.sources.episodeProgress.requestedEpisodeCount == 22)
        #expect(doc.metadata.sources.episodeProgress.returnedValidCount == 21)
        #expect(doc.metadata.sources.episodeProgress.notReturnedCount == 1)
        #expect(doc.records.episodeProgress[0].recordStatus == .returned)
        #expect(doc.records.episodeProgress[0].progressSeconds == 0)
        #expect(doc.records.episodeProgress[0].fieldStates?.progressSeconds == .present)
        #expect(doc.records.episodeProgress[1].recordStatus == .returned)
        #expect(doc.records.episodeProgress[1].progressSeconds == nil)
        #expect(doc.records.episodeProgress[1].fieldStates?.progressSeconds == .missing)
        #expect(doc.records.episodeProgress[2].recordStatus == .returned)
        #expect(doc.records.episodeProgress[2].progressSeconds == nil)
        #expect(doc.records.episodeProgress[2].fieldStates?.progressSeconds == .explicitNull)
        #expect(doc.records.episodeProgress[19].recordStatus == .notReturned)
        #expect(doc.records.episodeProgress[19].progressSeconds == nil)
    }

    @Test("Export handles repeated cursor, invalid cursor shape, max-pages cap, progress anomalies, and partial request failure")
    func cursorAnomaliesMaxPagesAndPartialFailure() async throws {
        let secClient = FakeSecItemClient()
        let store = KeychainCredentialStore(operations: secClient)
        try store.save(StoredCredentials(
            accessToken: "BOUNDARY_ACCESS",
            refreshToken: "BOUNDARY_REFRESH",
            deviceId: "DEV-B",
            savedAt: "2026-12-07T00:00:00Z"
        ))
        let transport = URLSessionTransport(protocolClasses: [MockURLProtocol.self])
        let outDir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: outDir) }

        // Scenario 1:
        // - subscriptions: hits max-pages=2 while cursor remains -> max_pages_reached (hasMore: true)
        // - favoriteComments: repeats cursor on page 2 -> cursor_anomaly (incomplete)
        // - playHistory: 2 valid episodes
        // - episodeProgress: returns 1 unrequested eid, 1 pid mismatch, and 1 valid eid -> rejects bad rows, keeps valid
        MockURLProtocol.reset { req in
            switch req.url.path {
            case "/v1/subscription/list":
                let skip = (req.bodyJSON?["loadMoreKey"] as? [String: Any])?["skip"] as? Int ?? 0
                return .response(status: 200, headers: [:], body: jsonData([
                    "data": [["pid": "p-\(skip)", "title": "Sub \(skip)", "author": "A"]],
                    "loadMoreKey": ["skip": skip + 1],
                ]))

            case "/v1/favorite/list":
                return .response(status: 200, headers: [:], body: jsonData(["data": []]))

            case "/v1/comment/collect/list":
                let isSecond = (req.bodyJSON?["loadMoreKey"] as? String) == "same-cursor-loop"
                return .response(status: 200, headers: [:], body: jsonData([
                    "data": [["id": isSecond ? "c2" : "c1", "collectedAt": "2024-06-01T00:00:00Z", "text": "ok", "episode": ["eid": "e1"]]],
                    "loadMoreKey": "same-cursor-loop",
                ]))

            case "/v1/episode-played/list-history":
                return .response(status: 200, headers: [:], body: jsonData([
                    "data": [
                        ["episode": ["eid": "ep-valid", "pid": "pid-1", "title": "T1", "duration": 100, "isFinished": false, "podcast": ["pid": "pid-1", "title": "P1"]]],
                        ["episode": ["eid": "ep-mismatch", "pid": "pid-1", "title": "T2", "duration": 100, "isFinished": false, "podcast": ["pid": "pid-1", "title": "P1"]]],
                    ],
                ]))

            case "/v1/playback-progress/list":
                return .response(status: 200, headers: [:], body: jsonData([
                    "data": [
                        ["eid": "unrequested-id", "pid": "pid-1", "progress": 10, "playedAt": "2024-06-01T00:00:00Z"],
                        ["eid": "ep-mismatch", "pid": "wrong-pid", "progress": 50, "playedAt": "2024-06-01T00:00:00Z"],
                        ["eid": "ep-valid", "pid": "pid-1", "progress": 25, "playedAt": "2024-06-01T00:00:00Z"],
                    ],
                ]))

            default:
                return .response(status: 404, headers: [:], body: Data())
            }
        }

        let partialOut = outDir.appendingPathComponent("partial-anomalies.json")
        let cli = ExporterCLI(io: FakeTerminalIO(), transport: transport, credentialStore: store)
        let exit1 = await cli.run(arguments: ["xyz-export", "export", "--output", partialOut.path, "--max-pages", "2"])
        // Incomplete due to cursor anomaly + integrity anomaly -> exits non-zero, writes partial file.
        #expect(exit1 != 0)
        let doc1 = try JSONDecoder().decode(ExportDocument.self, from: Data(contentsOf: partialOut))
        #expect(doc1.status.incomplete == true)
        #expect(doc1.metadata.sources.subscriptions.pagesSucceeded == 2)
        #expect(doc1.metadata.sources.subscriptions.hasMore == true)
        #expect(doc1.metadata.sources.subscriptions.hasMoreState == .moreAvailable)
        #expect(doc1.metadata.sources.subscriptions.stopReason == .maxPagesReached)
        #expect(doc1.metadata.sources.favoriteComments.pagesSucceeded == 2)
        #expect(doc1.metadata.sources.favoriteComments.stopReason == .cursorAnomaly)
        #expect(doc1.records.favoriteComments.count == 2)
        #expect(doc1.metadata.sources.episodeProgress.rejectedAnomalyCount == 1)
        #expect(doc1.metadata.sources.episodeProgress.anomalies.map(\.reason).contains("unrequested_eid"))
        #expect(doc1.metadata.sources.episodeProgress.anomalies.map(\.reason).contains("pid_mismatch"))
        #expect(doc1.records.episodeProgress.first { $0.eid == "ep-valid" }?.progressSeconds == 25)
        #expect(doc1.records.episodeProgress.first { $0.eid == "ep-mismatch" }?.recordStatus == .rejectedAnomaly)

        // Scenario 2: Invalid cursor shape for subscriptions (string instead of {skip} object) + progress request failure.
        MockURLProtocol.reset { req in
            switch req.url.path {
            case "/v1/subscription/list":
                return .response(status: 200, headers: [:], body: jsonData([
                    "data": [["pid": "p1", "title": "Sub 1", "author": "A"]],
                    "loadMoreKey": "unexpected-string-cursor",
                ]))
            case "/v1/favorite/list", "/v1/comment/collect/list":
                return .response(status: 200, headers: [:], body: jsonData(["data": []]))
            case "/v1/episode-played/list-history":
                return .response(status: 200, headers: [:], body: jsonData([
                    "data": [
                        ["episode": ["eid": "ep-fail", "pid": "pid-1", "title": "TFail", "duration": 50, "isFinished": false, "podcast": ["pid": "pid-1", "title": "P1"]]],
                    ],
                ]))
            case "/v1/playback-progress/list":
                return .response(status: 500, headers: [:], body: jsonData(["msg": "server error"]))
            default:
                return .response(status: 404, headers: [:], body: Data())
            }
        }

        let partialOut2 = outDir.appendingPathComponent("partial-fail.json")
        let exit2 = await cli.run(arguments: ["xyz-export", "export", "--output", partialOut2.path])
        #expect(exit2 != 0)
        let doc2 = try JSONDecoder().decode(ExportDocument.self, from: Data(contentsOf: partialOut2))
        #expect(doc2.status.incomplete == true)
        #expect(doc2.metadata.sources.subscriptions.stopReason == .cursorAnomaly)
        #expect(doc2.metadata.sources.episodeProgress.stopReason == .requestFailed)
        #expect(doc2.metadata.sources.episodeProgress.unverifiedCount == 1)
        #expect(doc2.records.episodeProgress[0].recordStatus == .unverifiedRequestFailed)
    }

    @Test("A missing area code cannot swallow the no-SMS login flag")
    func missingAreaCodeDoesNotConsumeAppCodeFlag() {
        #expect(throws: ExporterError.invalidArguments("--area-code requires a value")) {
            _ = try CLIParser.parse(arguments: ["xyz-export", "login", "--area-code", "--use-app-code"])
        }
    }

    @Test("CLI rejects invalid flags, out-of-range max-pages, and never passes secrets via arguments")
    func cliArgumentValidation() throws {
        #expect(throws: ExporterError.self) {
            _ = try CLIParser.parse(arguments: ["xyz-export", "export", "--output", "/tmp/a.json", "--max-pages", "101"])
        }
        #expect(throws: ExporterError.self) {
            _ = try CLIParser.parse(arguments: ["xyz-export", "export", "--output", "/tmp/a.json", "--max-pages", "0"])
        }
        #expect(throws: ExporterError.self) {
            _ = try CLIParser.parse(arguments: ["xyz-export", "login", "--phone", "13900001111"])
        }
        #expect(throws: ExporterError.self) {
            _ = try CLIParser.parse(arguments: ["xyz-export", "export", "--token", "secret"])
        }
    }
}
