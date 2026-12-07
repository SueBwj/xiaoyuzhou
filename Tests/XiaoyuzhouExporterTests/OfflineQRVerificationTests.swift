import Foundation
import Security
import Testing
@testable import XiaoyuzhouExporterCore

@Suite(.serialized)
struct OfflineQRVerificationTests {

    // MARK: - 1. Shipped CLI & Endpoint Boundary Unchanged (XIAO-10 / XIAO-11 Spec)

    @Test("Released CLI commands and production allowlist exclude QR login and reject web auth or write endpoints")
    func releasedCLIAndAllowlistRemainUnchanged() throws {
        // XIAO-10 / XIAO-11 constraint: QR verification stays offline and does not alter shipped commands.
        #expect(throws: ExporterError.invalidArguments("unknown command: qr")) {
            _ = try CLIParser.parse(arguments: ["xyz-export", "qr"])
        }
        #expect(throws: ExporterError.invalidArguments("unsupported login option: --qr")) {
            _ = try CLIParser.parse(arguments: ["xyz-export", "login", "--qr"])
        }
        #expect(!ExporterCLI.helpText.contains("qr"))

        let forbiddenForProductionExporter = [
            ("https://accounts.xiaoyuzhoufm.com/api/qr/create", "POST"),
            ("https://accounts.xiaoyuzhoufm.com/api/qr/poll", "POST"),
            ("https://accounts.xiaoyuzhoufm.com/api/qr/poll", "GET"),
            ("https://api.xiaoyuzhoufm.com/v1/user/me", "POST"),
            ("https://api.xiaoyuzhoufm.com/v1/playback-progress/update", "POST"),
            ("https://api.xiaoyuzhoufm.com/v1/episode-played/create", "POST"),
            ("https://evil.example/v1/episode-played/list-history", "POST"),
            ("http://api.xiaoyuzhoufm.com/v1/episode-played/list-history", "POST"),
        ]
        for (raw, method) in forbiddenForProductionExporter {
            #expect(throws: ExporterError.self) {
                _ = try NetworkPolicy.resolveOperation(url: URL(string: raw)!, method: method)
            }
        }
    }

    @Test("Offline QR transport enforces no-proxy, no-cookie, redirect blocking, and strict auth/read endpoint separation")
    func offlineQRTransportAndEndpointSeparation() async throws {
        let transport = OfflineQRTransport(protocolClasses: [OfflineMockURLProtocol.self])
        #expect(transport.configuration.connectionProxyDictionary as? [String: AnyHashable] == [:])
        #expect(transport.configuration.httpCookieStorage == nil)
        #expect(transport.configuration.httpShouldSetCookies == false)
        #expect(transport.configuration.urlCache == nil)

        // Auth verifier policy must refuse read/write endpoints and arbitrary hosts.
        let disallowedForQRAuth = [
            ("https://api.xiaoyuzhoufm.com/v1/episode-played/list-history", "POST"),
            ("https://api.xiaoyuzhoufm.com/v1/playback-progress/list", "POST"),
            ("https://api.xiaoyuzhoufm.com/v1/playback-progress/update", "POST"),
            ("https://api.xiaoyuzhoufm.com/app_auth_tokens.refresh", "POST"),
            ("https://evil.example/api/qr/poll", "POST"),
            ("http://accounts.xiaoyuzhoufm.com/api/qr/create", "POST"),
            ("https://accounts.xiaoyuzhoufm.com/api/qr/create?redirect=1", "POST"),
            ("https://accounts.xiaoyuzhoufm.com/api/qr/poll", "GET"),
        ]
        for (raw, method) in disallowedForQRAuth {
            #expect(throws: OfflineQRVerificationError.self) {
                _ = try OfflineQRNetworkPolicy.resolveAuthOperation(url: URL(string: raw)!, method: method)
            }
        }

        // Production XiaoyuzhouClient.performRead must also refuse auth operations.
        let secClient = FakeSecItemClient()
        let store = KeychainCredentialStore(operations: secClient)
        var creds = StoredCredentials(
            accessToken: "PLACEHOLDER_ACCESS",
            refreshToken: "PLACEHOLDER_REFRESH",
            deviceId: "PLACEHOLDER_DEV",
            savedAt: "2026-12-07T00:00:00Z"
        )
        let client = XiaoyuzhouClient(
            transport: URLSessionTransport(protocolClasses: [OfflineMockURLProtocol.self]),
            credentialStore: store
        )
        for authOp in [AllowedOperation.sendCode, .loginWithSMS, .refreshToken] {
            do {
                _ = try await client.performRead(operation: authOp, payload: [:], credentials: &creds)
                Issue.record("Expected auth operation \(authOp.rawValue) to be rejected by performRead")
            } catch let err as ExporterError {
                #expect(err.code == "disallowed_request")
            }
        }

        // Redirects on QR auth requests must be blocked without following target URL.
        OfflineMockURLProtocol.reset { _ in
            .redirect(status: 302, location: "https://evil.example/steal-qr-session")
        }
        do {
            _ = try await transport.send(operation: .createSession, headers: [:], body: Data("{}".utf8))
            Issue.record("Expected HTTP 302 redirect on QR createSession to be blocked")
        } catch let err as OfflineQRVerificationError {
            #expect(err == .redirectRejected(status: 302))
        }
        let recorded = OfflineMockURLProtocol.recordedRequests()
        #expect(recorded.count == 1)
        #expect(recorded[0].url.host == "accounts.xiaoyuzhoufm.com")
    }

    // MARK: - 2. Offline QR State Machine: Waiting, Confirm, Cancel, Expiry, 429, Identity, Stale Session

    @Test("QR flow waits across waiting/scanned polls and saves non-synchronizable credentials only on explicit confirm with matching identity")
    func qrWaitingScannedThenConfirmedSavesCompleteCredentials() async throws {
        let secClient = FakeSecItemClient()
        let store = KeychainCredentialStore(operations: secClient)
        let transport = OfflineQRTransport(protocolClasses: [OfflineMockURLProtocol.self])

        final class PollCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func next() -> Int {
                lock.lock()
                defer { lock.unlock() }
                value += 1
                return value
            }
        }
        let pollCounter = PollCounter()

        OfflineMockURLProtocol.reset { req in
            switch req.url.path {
            case "/api/qr/create":
                return .response(
                    status: 200,
                    headers: [:],
                    body: jsonData([
                        "data": [
                            "sessionId": "qr-sess-001",
                            "qrUrl": "https://accounts.xiaoyuzhoufm.com/qr/placeholder-001",
                            "expiresInSeconds": 120,
                        ]
                    ])
                )
            case "/api/qr/poll":
                let attempt = pollCounter.next()
                if attempt == 1 {
                    // Waiting state must not save credentials even if unexpected fields are absent or present.
                    return .response(status: 200, headers: [:], body: jsonData([
                        "data": ["sessionId": "qr-sess-001", "status": "waiting"]
                    ]))
                }
                if attempt == 2 {
                    // Scanned on phone, awaiting explicit tap confirmation; speculative token fields must be ignored.
                    return .response(status: 200, headers: [
                        "x-jike-access-token": "UNCONFIRMED_SHOULD_NOT_SAVE"
                    ], body: jsonData([
                        "data": ["sessionId": "qr-sess-001", "status": "scanned"]
                    ]))
                }
                return .response(
                    status: 200,
                    headers: [
                        "x-jike-access-token": "PLACEHOLDER_QR_ACCESS_1",
                        "x-jike-refresh-token": "PLACEHOLDER_QR_REFRESH_1",
                    ],
                    body: jsonData([
                        "data": [
                            "sessionId": "qr-sess-001",
                            "status": "confirmed",
                            "webUid": "PLACEHOLDER_UID_100",
                        ]
                    ])
                )
            case "/v1/user/me":
                #expect(req.headers["x-jike-access-token"] == "PLACEHOLDER_QR_ACCESS_1")
                return .response(
                    status: 200,
                    headers: [:],
                    body: jsonData(["data": ["uid": "PLACEHOLDER_UID_100"]])
                )
            default:
                return .response(status: 404, headers: [:], body: Data())
            }
        }

        let verifier = OfflineQRProtocolVerifier(
            transport: transport,
            credentialStore: store,
            clock: { Date(timeIntervalSince1970: 1_765_000_000) },
            deviceIdGenerator: { "OFFLINE-QR-DEV-1" }
        )
        let outcome = try await verifier.verifyLogin(expectedAccountUid: "PLACEHOLDER_UID_100", maxPolls: 5)

        #expect(outcome.sessionId == "qr-sess-001")
        #expect(outcome.verifiedUid == "PLACEHOLDER_UID_100")
        #expect(outcome.pollCount == 3)

        // QR web create/poll calls must not leak App device or token headers.
        let requests = OfflineMockURLProtocol.recordedRequests()
        #expect(requests.map(\.url.path) == [
            "/api/qr/create",
            "/api/qr/poll",
            "/api/qr/poll",
            "/api/qr/poll",
            "/v1/user/me",
        ])
        for webReq in requests.prefix(4) {
            let lowerHeaders = Dictionary(uniqueKeysWithValues: webReq.headers.map { ($0.key.lowercased(), $0.value) })
            #expect(lowerHeaders["x-jike-access-token"] == nil)
            #expect(lowerHeaders["x-jike-refresh-token"] == nil)
            #expect(lowerHeaders["x-jike-device-id"] == nil)
        }

        let added = try #require(secClient.lastAddedAttributes)
        #expect((added[kSecAttrSynchronizable as String] as? Bool) == false)
        #expect((added[kSecAttrAccessible as String] as? String) == (kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String))
        let saved = try #require(try store.load())
        #expect(saved.accessToken == "PLACEHOLDER_QR_ACCESS_1")
        #expect(saved.refreshToken == "PLACEHOLDER_QR_REFRESH_1")
        #expect(saved.deviceId == "OFFLINE-QR-DEV-1")
    }

    @Test("QR rejections (cancel, expire, 429, incomplete credentials, identity mismatch, unconfirmed poll limit) never touch stored credentials")
    func qrFailureModesPreserveExistingSession() async throws {
        let secClient = FakeSecItemClient()
        let store = KeychainCredentialStore(operations: secClient)
        let priorCredentials = StoredCredentials(
            accessToken: "PRIOR_VALID_ACCESS",
            refreshToken: "PRIOR_VALID_REFRESH",
            deviceId: "PRIOR-DEV-1",
            savedAt: "2026-12-07T00:00:00Z"
        )
        try store.save(priorCredentials)

        let transport = OfflineQRTransport(protocolClasses: [OfflineMockURLProtocol.self])

        struct FailureCase {
            let name: String
            let maxPolls: Int
            let cancelAfterPoll: Int?
            let advanceClockOnPoll: Bool
            let expectedError: OfflineQRVerificationError
            let handler: @Sendable (RecordedRequest) -> MockProtocolResult
        }

        let cases: [FailureCase] = [
            FailureCase(
                name: "server_cancelled",
                maxPolls: 3,
                cancelAfterPoll: nil,
                advanceClockOnPoll: false,
                expectedError: .cancelled,
                handler: { req in
                    if req.url.path == "/api/qr/create" {
                        return .response(status: 200, headers: [:], body: jsonData([
                            "data": ["sessionId": "s-cancel", "qrUrl": "https://accounts.xiaoyuzhoufm.com/qr/c", "expiresInSeconds": 60]
                        ]))
                    }
                    return .response(status: 200, headers: [:], body: jsonData([
                        "data": ["sessionId": "s-cancel", "status": "cancelled"]
                    ]))
                }
            ),
            FailureCase(
                name: "client_cancelled_while_waiting",
                maxPolls: 3,
                cancelAfterPoll: 1,
                advanceClockOnPoll: false,
                expectedError: .cancelled,
                handler: { req in
                    if req.url.path == "/api/qr/create" {
                        return .response(status: 200, headers: [:], body: jsonData([
                            "data": ["sessionId": "s-client-cancel", "qrUrl": "https://accounts.xiaoyuzhoufm.com/qr/cc", "expiresInSeconds": 60]
                        ]))
                    }
                    return .response(status: 200, headers: [:], body: jsonData([
                        "data": ["sessionId": "s-client-cancel", "status": "waiting"]
                    ]))
                }
            ),
            FailureCase(
                name: "server_expired",
                maxPolls: 3,
                cancelAfterPoll: nil,
                advanceClockOnPoll: false,
                expectedError: .expired,
                handler: { req in
                    if req.url.path == "/api/qr/create" {
                        return .response(status: 200, headers: [:], body: jsonData([
                            "data": ["sessionId": "s-exp", "qrUrl": "https://accounts.xiaoyuzhoufm.com/qr/e", "expiresInSeconds": 60]
                        ]))
                    }
                    return .response(status: 200, headers: [:], body: jsonData([
                        "data": ["sessionId": "s-exp", "status": "expired"]
                    ]))
                }
            ),
            FailureCase(
                name: "local_ttl_expired",
                maxPolls: 3,
                cancelAfterPoll: nil,
                advanceClockOnPoll: true,
                expectedError: .expired,
                handler: { _ in
                    .response(status: 200, headers: [:], body: jsonData([
                        "data": ["sessionId": "s-ttl", "qrUrl": "https://accounts.xiaoyuzhoufm.com/qr/t", "expiresInSeconds": 10]
                    ]))
                }
            ),
            FailureCase(
                name: "rate_limited_429",
                maxPolls: 3,
                cancelAfterPoll: nil,
                advanceClockOnPoll: false,
                expectedError: .rateLimited(status: 429),
                handler: { req in
                    if req.url.path == "/api/qr/create" {
                        return .response(status: 200, headers: [:], body: jsonData([
                            "data": ["sessionId": "s-429", "qrUrl": "https://accounts.xiaoyuzhoufm.com/qr/r", "expiresInSeconds": 60]
                        ]))
                    }
                    return .response(status: 429, headers: ["Retry-After": "30"], body: jsonData(["code": 429]))
                }
            ),
            FailureCase(
                name: "missing_refresh_token",
                maxPolls: 3,
                cancelAfterPoll: nil,
                advanceClockOnPoll: false,
                expectedError: .incompleteCredentials,
                handler: { req in
                    if req.url.path == "/api/qr/create" {
                        return .response(status: 200, headers: [:], body: jsonData([
                            "data": ["sessionId": "s-partial", "qrUrl": "https://accounts.xiaoyuzhoufm.com/qr/p", "expiresInSeconds": 60]
                        ]))
                    }
                    return .response(
                        status: 200,
                        headers: ["x-jike-access-token": "ONLY_ACCESS_NO_REFRESH"],
                        body: jsonData(["data": ["sessionId": "s-partial", "status": "confirmed", "webUid": "UID_1"]])
                    )
                }
            ),
            FailureCase(
                name: "identity_mismatch",
                maxPolls: 3,
                cancelAfterPoll: nil,
                advanceClockOnPoll: false,
                expectedError: .identityMismatch(webUid: "UID_WEB_A", listenerUid: "UID_LISTENER_B"),
                handler: { req in
                    switch req.url.path {
                    case "/api/qr/create":
                        return .response(status: 200, headers: [:], body: jsonData([
                            "data": ["sessionId": "s-uid", "qrUrl": "https://accounts.xiaoyuzhoufm.com/qr/u", "expiresInSeconds": 60]
                        ]))
                    case "/api/qr/poll":
                        return .response(
                            status: 200,
                            headers: [
                                "x-jike-access-token": "BAD_UID_ACCESS",
                                "x-jike-refresh-token": "BAD_UID_REFRESH",
                            ],
                            body: jsonData([
                                "data": ["sessionId": "s-uid", "status": "confirmed", "webUid": "UID_WEB_A"]
                            ])
                        )
                    default:
                        return .response(status: 200, headers: [:], body: jsonData([
                            "data": ["uid": "UID_LISTENER_B"]
                        ]))
                    }
                }
            ),
            FailureCase(
                name: "waiting_poll_limit_exceeded",
                maxPolls: 2,
                cancelAfterPoll: nil,
                advanceClockOnPoll: false,
                expectedError: .pollLimitExceeded,
                handler: { req in
                    if req.url.path == "/api/qr/create" {
                        return .response(status: 200, headers: [:], body: jsonData([
                            "data": ["sessionId": "s-wait", "qrUrl": "https://accounts.xiaoyuzhoufm.com/qr/w", "expiresInSeconds": 60]
                        ]))
                    }
                    return .response(status: 200, headers: [:], body: jsonData([
                        "data": ["sessionId": "s-wait", "status": "waiting"]
                    ]))
                }
            ),
        ]

        for testCase in cases {
            final class ClockTicks: @unchecked Sendable {
                private let lock = NSLock()
                private var calls = 0
                func now(advance: Bool) -> Date {
                    lock.lock()
                    defer { lock.unlock() }
                    calls += 1
                    let base = Date(timeIntervalSince1970: 1_765_000_000)
                    if advance && calls > 1 {
                        return base.addingTimeInterval(30)
                    }
                    return base
                }
            }
            let clock = ClockTicks()
            OfflineMockURLProtocol.reset(handler: testCase.handler)
            let verifier = OfflineQRProtocolVerifier(
                transport: transport,
                credentialStore: store,
                clock: { clock.now(advance: testCase.advanceClockOnPoll) }
            )

            do {
                _ = try await verifier.verifyLogin(
                    maxPolls: testCase.maxPolls,
                    shouldCancelAfterPoll: testCase.cancelAfterPoll
                )
                Issue.record("Expected failure for case \(testCase.name)")
            } catch let err as OfflineQRVerificationError {
                #expect(err == testCase.expectedError, "Mismatch for case \(testCase.name)")
            }

            // Existing valid credentials must remain untouched after every rejected QR attempt.
            #expect(try store.load() == priorCredentials)
        }
    }

    @Test("Late confirmed response from a superseded QR session cannot overwrite a newer active session")
    func staleSessionResponseCannotOverwriteNewerSession() async throws {
        let secClient = FakeSecItemClient()
        let store = KeychainCredentialStore(operations: secClient)
        let activeSessionCredentials = StoredCredentials(
            accessToken: "NEWER_SESSION_ACCESS",
            refreshToken: "NEWER_SESSION_REFRESH",
            deviceId: "DEV-NEWER",
            savedAt: "2026-12-07T01:00:00Z"
        )
        try store.save(activeSessionCredentials)

        let transport = OfflineQRTransport(protocolClasses: [OfflineMockURLProtocol.self])
        let verifier = OfflineQRProtocolVerifier(transport: transport, credentialStore: store)
        let oldTicket = OfflineQRSessionTicket(
            sessionId: "qr-old-session",
            qrPayloadURL: URL(string: "https://accounts.xiaoyuzhoufm.com/qr/old")!,
            expiresAt: Date(timeIntervalSinceNow: 120)
        )

        // Even if the server delivers a late `confirmed` payload with tokens for the old session,
        // the active session pointer has already moved to `qr-new-session`.
        OfflineMockURLProtocol.reset { req in
            if req.url.path == "/api/qr/poll" {
                return .response(
                    status: 200,
                    headers: [
                        "x-jike-access-token": "STALE_OLD_ACCESS",
                        "x-jike-refresh-token": "STALE_OLD_REFRESH",
                    ],
                    body: jsonData([
                        "data": [
                            "sessionId": "qr-old-session",
                            "status": "confirmed",
                            "webUid": "PLACEHOLDER_UID_100",
                        ]
                    ])
                )
            }
            return .response(status: 200, headers: [:], body: jsonData(["data": ["uid": "PLACEHOLDER_UID_100"]]))
        }

        do {
            _ = try await verifier.pollAndConfirm(
                ticket: oldTicket,
                activeSessionIdProvider: { "qr-new-session" },
                maxPolls: 2
            )
            Issue.record("Expected stale session response to be rejected")
        } catch let err as OfflineQRVerificationError {
            #expect(err == .staleSessionResponse(expected: "qr-new-session", received: "qr-old-session"))
        }

        // Also guard against a server poll returning a different sessionId than requested.
        OfflineMockURLProtocol.reset { _ in
            .response(
                status: 200,
                headers: [
                    "x-jike-access-token": "WRONG_SESS_ACCESS",
                    "x-jike-refresh-token": "WRONG_SESS_REFRESH",
                ],
                body: jsonData([
                    "data": [
                        "sessionId": "qr-unrelated-session",
                        "status": "confirmed",
                        "webUid": "PLACEHOLDER_UID_100",
                    ]
                ])
            )
        }
        do {
            _ = try await verifier.pollAndConfirm(
                ticket: oldTicket,
                activeSessionIdProvider: { "qr-old-session" },
                maxPolls: 2
            )
            Issue.record("Expected mismatched sessionId response to be rejected")
        } catch let err as OfflineQRVerificationError {
            #expect(err == .staleSessionResponse(expected: "qr-old-session", received: "qr-unrelated-session"))
        }

        #expect(try store.load() == activeSessionCredentials)
    }

    // MARK: - 3. Chained Export Verification: Allowlist, History Pagination, Progress States, 401 Single Refresh

    @Test("QR-verified credentials drive allowlisted history pagination, <=20 progress batching, state distinctions, and 401 single retry")
    func qrSessionDrivesExportPaginationProgressAnd401SingleRetry() async throws {
        let secClient = FakeSecItemClient()
        let store = KeychainCredentialStore(operations: secClient)
        let qrTransport = OfflineQRTransport(protocolClasses: [OfflineMockURLProtocol.self])
        let verifier = OfflineQRProtocolVerifier(
            transport: qrTransport,
            credentialStore: store,
            clock: { Date(timeIntervalSince1970: 1_765_000_000) },
            deviceIdGenerator: { "OFFLINE-QR-CHAIN-DEV" }
        )

        // Phase 1: Complete offline QR verification with JSON/Cookie token delivery and matching identity.
        OfflineMockURLProtocol.reset { req in
            switch req.url.path {
            case "/api/qr/create":
                return .response(status: 200, headers: [:], body: jsonData([
                    "data": [
                        "sessionId": "qr-chain-01",
                        "qrUrl": "https://accounts.xiaoyuzhoufm.com/qr/chain-01",
                        "expiresInSeconds": 120,
                    ]
                ]))
            case "/api/qr/poll":
                return .response(
                    status: 200,
                    headers: [
                        "Set-Cookie": "x-jike-access-token=QR_ACCESS_V1; Path=/; HttpOnly, x-jike-refresh-token=QR_REFRESH_V1; Path=/; HttpOnly"
                    ],
                    body: jsonData([
                        "data": [
                            "sessionId": "qr-chain-01",
                            "status": "confirmed",
                            "webUid": "PLACEHOLDER_CHAIN_UID",
                        ]
                    ])
                )
            case "/v1/user/me":
                return .response(status: 200, headers: [:], body: jsonData([
                    "data": ["user": ["uid": "PLACEHOLDER_CHAIN_UID"]]
                ]))
            default:
                return .response(status: 404, headers: [:], body: Data())
            }
        }

        let qrOutcome = try await verifier.verifyLogin(expectedAccountUid: "PLACEHOLDER_CHAIN_UID")
        #expect(qrOutcome.storedCredentials.accessToken == "QR_ACCESS_V1")

        // Phase 2: Run production ExporterCLI using the QR-seeded CredentialStore.
        // Simulate 401 on play_history page 1 -> single refresh -> atomic replace -> retry once ->
        // 2 pages of play history (21 unique episodes + 1 duplicate = 22 rows) -> 2 progress batches (20 + 1).
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func next() -> Int {
                lock.lock()
                defer { lock.unlock() }
                value += 1
                return value
            }
        }
        let historyPage1Calls = Counter()
        let refreshCalls = Counter()

        var historyPage1Entries: [[String: Any]] = []
        for idx in 1...20 {
            historyPage1Entries.append([
                "episode": [
                    "eid": String(format: "qr-ep-%02d", idx),
                    "pid": "qr-pod-1",
                    "title": "Placeholder Episode \(idx)",
                    "duration": idx == 1 ? 0 : 900 + idx,
                    "isFinished": idx == 1,
                    "pubDate": "2024-01-01T00:00:00.000Z",
                    "podcast": ["pid": "qr-pod-1", "title": "Placeholder Show"],
                ]
            ])
        }
        let historyPage2Entries: [[String: Any]] = [
            [
                "episode": [
                    "eid": "qr-ep-21",
                    "pid": "qr-pod-1",
                    "title": "Placeholder Episode 21",
                    "duration": 1800,
                    "isFinished": false,
                    "podcast": ["pid": "qr-pod-1", "title": "Placeholder Show"],
                ]
            ],
            // Duplicate episode 1 at row 22 to confirm duplicate marker and deduped progress lookup.
            [
                "episode": [
                    "eid": "qr-ep-01",
                    "pid": "qr-pod-1",
                    "title": "Placeholder Episode 1",
                    "duration": 0,
                    "isFinished": true,
                    "podcast": ["pid": "qr-pod-1", "title": "Placeholder Show"],
                ]
            ],
        ]

        let historyPage1Body = jsonData([
            "data": historyPage1Entries,
            "loadMoreKey": "qr-history-cursor-2",
        ])
        let historyPage2Body = jsonData([
            "data": historyPage2Entries,
            "loadMoreKey": NSNull(),
        ])

        OfflineMockURLProtocol.reset { req in
            switch req.url.path {
            case "/v1/subscription/list", "/v1/favorite/list", "/v1/comment/collect/list":
                return .response(status: 200, headers: [:], body: jsonData(["data": []]))

            case "/v1/episode-played/list-history":
                if let cursor = req.bodyJSON?["loadMoreKey"] as? String {
                    #expect(cursor == "qr-history-cursor-2")
                    #expect(req.headers["x-jike-access-token"] == "QR_ACCESS_V2")
                    return .response(status: 200, headers: [:], body: historyPage2Body)
                }
                let call = historyPage1Calls.next()
                if call == 1 {
                    #expect(req.headers["x-jike-access-token"] == "QR_ACCESS_V1")
                    return .response(status: 401, headers: [:], body: jsonData(["code": 401]))
                }
                #expect(req.headers["x-jike-access-token"] == "QR_ACCESS_V2")
                return .response(status: 200, headers: [:], body: historyPage1Body)

            case "/app_auth_tokens.refresh":
                _ = refreshCalls.next()
                #expect(req.headers["x-jike-access-token"] == "QR_ACCESS_V1")
                #expect(req.headers["x-jike-refresh-token"] == "QR_REFRESH_V1")
                #expect(req.headers["x-jike-device-id"] == "OFFLINE-QR-CHAIN-DEV")
                return .response(
                    status: 200,
                    headers: [:],
                    body: jsonData([
                        "success": true,
                        "x-jike-access-token": "QR_ACCESS_V2",
                        "x-jike-refresh-token": "QR_REFRESH_V2",
                    ])
                )

            case "/v1/playback-progress/list":
                #expect(req.headers["x-jike-access-token"] == "QR_ACCESS_V2")
                let eids = (req.bodyJSON?["eids"] as? [String]) ?? []
                #expect(eids.count <= 20)
                if eids.count == 20 {
                    var rows: [[String: Any]] = []
                    for (offset, eid) in eids.enumerated() {
                        let num = offset + 1
                        if num == 1 {
                            rows.append(["eid": eid, "pid": "qr-pod-1", "progress": 0, "playedAt": "2024-06-01T00:00:00.000Z"])
                        } else if num == 2 {
                            // Missing `progress` key
                            rows.append(["eid": eid, "pid": "qr-pod-1", "playedAt": "2024-06-01T01:00:00.000Z"])
                        } else if num == 3 {
                            // Explicit `null` progress
                            rows.append(["eid": eid, "pid": "qr-pod-1", "progress": NSNull(), "playedAt": NSNull()])
                        } else if num < 20 {
                            rows.append(["eid": eid, "pid": "qr-pod-1", "progress": 2215, "playedAt": "2024-06-01T02:00:00.000Z"])
                        }
                        // num == 20 omitted -> `not_returned`
                    }
                    return .response(status: 200, headers: [:], body: jsonData(["data": rows]))
                }
                return .response(status: 200, headers: [:], body: jsonData([
                    "data": [["eid": "qr-ep-21", "pid": "qr-pod-1", "progress": 42, "playedAt": "2024-06-02T00:00:00.000Z"]]
                ]))

            default:
                return .response(status: 404, headers: [:], body: Data())
            }
        }

        let outDir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: outDir) }
        let outFile = outDir.appendingPathComponent("qr-chain-export.json")

        let exportTransport = URLSessionTransport(protocolClasses: [OfflineMockURLProtocol.self])
        let io = FakeTerminalIO()
        let cli = ExporterCLI(io: io, transport: exportTransport, credentialStore: store)
        let exitCode = await cli.run(arguments: ["xyz-export", "export", "--output", outFile.path])
        #expect(exitCode == 0)

        // Verify allowlist paths called: never sendCode, never loginWithSMS, never QR web routes; refresh called once.
        let exportPaths = OfflineMockURLProtocol.recordedRequests().map(\.url.path)
        #expect(exportPaths.filter { $0 == "/app_auth_tokens.refresh" }.count == 1)
        #expect(!exportPaths.contains("/v1/auth/sendCode"))
        #expect(!exportPaths.contains("/v1/auth/loginOrSignUpWithSMS"))
        #expect(!exportPaths.contains("/api/qr/create"))
        #expect(!exportPaths.contains("/api/qr/poll"))

        // Atomic credential replacement happened before retrying.
        let refreshedCreds = try #require(try store.load())
        #expect(refreshedCreds.accessToken == "QR_ACCESS_V2")
        #expect(refreshedCreds.refreshToken == "QR_REFRESH_V2")
        #expect(refreshedCreds.deviceId == "OFFLINE-QR-CHAIN-DEV")

        // Verify history pagination and progress state boundaries in exported JSON.
        let rawText = try String(contentsOf: outFile, encoding: .utf8)
        #expect(!rawText.contains("QR_ACCESS_V1"))
        #expect(!rawText.contains("QR_ACCESS_V2"))
        #expect(!rawText.contains("QR_REFRESH_V1"))
        #expect(!rawText.contains("QR_REFRESH_V2"))
        #expect(!rawText.contains("qr-history-cursor-2"))
        #expect(!rawText.contains("pubDate"))

        let doc = try JSONDecoder().decode(ExportDocument.self, from: Data(rawText.utf8))
        #expect(doc.metadata.sources.playHistory.pagesSucceeded == 2)
        #expect(doc.metadata.sources.playHistory.stopReason == .exhausted)
        try #require(doc.records.playHistory.count == 22)
        #expect(doc.records.playHistory[21].eid == "qr-ep-01")
        #expect(doc.records.playHistory[21].isDuplicateEpisode == true)
        #expect(doc.records.playHistory[21].occurrenceIndex == 2)

        #expect(doc.metadata.sources.episodeProgress.requestsAttempted == 2)
        #expect(doc.metadata.sources.episodeProgress.requestsSucceeded == 2)
        #expect(doc.metadata.sources.episodeProgress.requestedEpisodeCount == 21)
        #expect(doc.metadata.sources.episodeProgress.returnedValidCount == 20)
        #expect(doc.metadata.sources.episodeProgress.notReturnedCount == 1)
        try #require(doc.records.episodeProgress.count == 21)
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
        #expect(doc.records.episodeProgress[20].progressSeconds == 42)
    }

    @Test("401 retry stops after one refresh, 429 never refreshes, and progress failure or fractional values never coerce to 0")
    func authRetryBounds429AndProgressFailureSemantics() async throws {
        let secClient = FakeSecItemClient()
        let store = KeychainCredentialStore(operations: secClient)
        let seedCreds = StoredCredentials(
            accessToken: "QR_SEED_ACCESS",
            refreshToken: "QR_SEED_REFRESH",
            deviceId: "QR-DEV-BOUND",
            savedAt: "2026-12-07T00:00:00Z"
        )
        try store.save(seedCreds)

        let transport = URLSessionTransport(protocolClasses: [OfflineMockURLProtocol.self])
        let outDir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: outDir) }

        // Case 1: Retried read still returns 401 -> stops with authExpired and only 1 refresh attempt.
        final class RefreshCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var count = 0
            func inc() -> Int {
                lock.lock()
                defer { lock.unlock() }
                count += 1
                return count
            }
        }
        let refreshCount = RefreshCounter()
        OfflineMockURLProtocol.reset { req in
            if req.url.path == "/app_auth_tokens.refresh" {
                _ = refreshCount.inc()
                return .response(status: 200, headers: [:], body: jsonData([
                    "success": true,
                    "x-jike-access-token": "QR_REFRESHED_ACCESS_STILL_401",
                    "x-jike-refresh-token": "QR_REFRESHED_REFRESH_STILL_401",
                ]))
            }
            if req.url.path == "/v1/subscription/list" {
                return .response(status: 401, headers: [:], body: jsonData(["code": 401]))
            }
            return .response(status: 200, headers: [:], body: jsonData(["data": []]))
        }

        let cli = ExporterCLI(io: FakeTerminalIO(), transport: transport, credentialStore: store)
        let double401Out = outDir.appendingPathComponent("double-401.json")
        let double401Exit = await cli.run(arguments: ["xyz-export", "export", "--output", double401Out.path])
        #expect(double401Exit != 0)
        // Exactly one refresh attempt on the first 401; retry 401 stops that source without looping.
        let subCalls = OfflineMockURLProtocol.recordedRequests().filter { $0.url.path == "/v1/subscription/list" }
        let refCalls = OfflineMockURLProtocol.recordedRequests().filter { $0.url.path == "/app_auth_tokens.refresh" }
        #expect(subCalls.count == 2)
        #expect(refCalls.count == 1)

        // Case 2: 429 on read does not trigger refresh; progress batch failure + fractional progress (12.5)
        // are marked unverifiedRequestFailed / rejectedAnomaly and never zero-filled.
        try store.save(seedCreds)
        var twoBatchHistory: [[String: Any]] = []
        for idx in 1...21 {
            twoBatchHistory.append([
                "episode": [
                    "eid": String(format: "frac-ep-%02d", idx),
                    "pid": "frac-pod-1",
                    "title": "Ep \(idx)",
                    "duration": 600,
                    "isFinished": false,
                    "podcast": ["pid": "frac-pod-1", "title": "Show"],
                ]
            ])
        }

        let twoBatchHistoryBody = jsonData(["data": twoBatchHistory])

        OfflineMockURLProtocol.reset { req in
            switch req.url.path {
            case "/v1/subscription/list":
                return .response(status: 429, headers: [:], body: jsonData(["code": 429, "msg": "rate limited"]))
            case "/v1/favorite/list", "/v1/comment/collect/list":
                return .response(status: 200, headers: [:], body: jsonData(["data": []]))
            case "/v1/episode-played/list-history":
                return .response(status: 200, headers: [:], body: twoBatchHistoryBody)
            case "/v1/playback-progress/list":
                let eids = (req.bodyJSON?["eids"] as? [String]) ?? []
                if eids.count == 20 {
                    var rows: [[String: Any]] = [
                        ["eid": "frac-ep-01", "pid": "frac-pod-1", "progress": 12.5, "playedAt": "2024-06-01T00:00:00Z"]
                    ]
                    for eid in eids.dropFirst() {
                        rows.append(["eid": eid, "pid": "frac-pod-1", "progress": 90, "playedAt": "2024-06-01T00:00:00Z"])
                    }
                    return .response(status: 200, headers: [:], body: jsonData(["data": rows]))
                }
                // Second batch fails with 500 -> must become unverified_request_failed, never 0.
                return .response(status: 500, headers: [:], body: jsonData(["msg": "upstream error"]))
            default:
                return .response(status: 404, headers: [:], body: Data())
            }
        }

        let anomalyOut = outDir.appendingPathComponent("anomaly.json")
        let anomalyExit = await cli.run(arguments: ["xyz-export", "export", "--output", anomalyOut.path])
        #expect(anomalyExit != 0)
        #expect(!OfflineMockURLProtocol.recordedRequests().contains { $0.url.path == "/app_auth_tokens.refresh" })

        let doc = try JSONDecoder().decode(ExportDocument.self, from: Data(contentsOf: anomalyOut))
        #expect(doc.status.incomplete == true)
        #expect(doc.metadata.sources.subscriptions.error?.code == "http_failure")
        #expect(doc.metadata.sources.subscriptions.error?.status == 429)
        try #require(doc.records.episodeProgress.count == 21)
        #expect(doc.records.episodeProgress[0].recordStatus == .rejectedAnomaly)
        #expect(doc.records.episodeProgress[0].anomalyReason == "invalid_progress_field_type")
        #expect(doc.records.episodeProgress[0].progressSeconds == nil)
        #expect(doc.records.episodeProgress[20].recordStatus == .unverifiedRequestFailed)
        #expect(doc.records.episodeProgress[20].progressSeconds == nil)
    }
}
