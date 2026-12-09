import Foundation
import Testing
@_spi(OfflineSessionTesting) @testable import XiaoyuzhouExporterCore
@_spi(OfflineSessionTesting) @testable import XYZAXICore

private final class OfflineTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value = ContinuousClock.now
    var now: ContinuousClock.Instant { lock.withLock { value } }
    func advance(_ instant: ContinuousClock.Instant) { lock.withLock { value = instant } }
}

private struct OfflineTestDisplay: QRLoginPresentation {
    func show(payload: Data) throws {}
    func clear() {}
    func confirmReplacement() async -> Bool { false }
}

private struct OfflineTestTransport: QRLoginTransport {
    let state: QRLogin.State
    var mismatch = false
    var identitiesMatch = true
    var emptyIdentity = false
    func create() async throws -> QRLogin.Ticket {
        .init(sessionID: "fixture-challenge", payload: Data([1]), expiresIn: .seconds(10), minimumPollInterval: .seconds(1))
    }
    func poll(sessionID: String) async throws -> QRLogin.Reply {
        .init(sessionID: mismatch ? "other-challenge" : sessionID, state: state)
    }
    func webIdentity(accessToken: String) async throws -> String { emptyIdentity ? "" : "fixture-identity" }
    func listenerIdentity(accessToken: String) async throws -> String { identitiesMatch ? "fixture-identity" : "other-identity" }
}

@Suite("XIAO-41 synthetic offline login")
struct OfflineLoginTests {
    private func withStore(_ body: (URL, OfflineSessionStore) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let store = OfflineSessionStore(root: root)
        try store.initialize()
        try await body(root, store)
    }

    @Test("CLI parses explicit offline login before invoking a synthetic session")
    func cli() async throws {
        try await withStore { _, store in
            let result = await CLI.runAsync(["auth", "login", "--offline", "--format", "json"], offlineLogin: {
                try await OfflineLogin.run(store: store)
            })
            #expect(result.exitCode == 0)
            if result.output.contains("unique-synthetic-secret-marker") { Issue.record("Success output leaked a marker") }
            let json = try #require(JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: String])
            if json != ["mode": "offline", "status": "session_established", "scope": "invocation"] {
                Issue.record("Unexpected login result")
            }
            let saved = try store.sessionSnapshot()
            #expect(saved.generation == 1)
            if saved.credentials?.accessToken != "synthetic-access" || saved.credentials?.refreshToken != "synthetic-refresh" {
                Issue.record("Synthetic credentials were not saved")
            }
            let rejected = await CLI.runAsync(["auth", "login", "private-marker"], offlineLogin: {
                Issue.record("Invalid input dispatched login")
            })
            #expect(rejected.exitCode == 2)
            if rejected.output.contains("private-marker") { Issue.record("Validation output leaked a marker") }
            #expect(try store.sessionSnapshot().generation == 1)
        }
    }

    @Test("CLI output never exposes synthetic markers, including on failure")
    func privacyAndValidation() async {
        let marker = "unique-synthetic-secret-marker"
        func safe(_ output: String) -> Bool { !output.contains(marker) }
        if safe(marker) { Issue.record("Privacy scanner accepted a leaked marker") }
        for arguments in [["auth", "login", "--unknown"], ["auth", "login", "--offline", "--offline"],
                          ["auth", "login", "--offline", marker], ["auth", "login", "--offline", "--format", "xml"]] {
            let result = await CLI.runAsync(arguments, offlineLogin: { Issue.record("Invalid arguments dispatched login") })
            #expect(result.exitCode == 2)
            if !safe(result.output) { Issue.record("Validation output leaked a marker") }
        }
        struct SensitiveFailure: Error { let detail: String }
        let failure = await CLI.runAsync(["auth", "login", "--offline"], offlineLogin: { throw SensitiveFailure(detail: marker) })
        #expect(failure.exitCode == 1)
        if !safe(failure.output) { Issue.record("Failure output leaked a marker") }
        let help = await CLI.runAsync(["auth", "login", "--help"], offlineLogin: { Issue.record("Help dispatched login") })
        #expect(help.exitCode == 0)
        if !safe(help.output) { Issue.record("Help output leaked a marker") }
    }

    @Test("Rejected QR replies leave the first session empty")
    func invalidReplies() async throws {
        let confirmed = QRLogin.State.confirmed(access: ["fixture-access"], refresh: ["fixture-refresh"], deviceID: "fixture-device")
        let transports = [
            OfflineTestTransport(state: .expired), OfflineTestTransport(state: .used),
            OfflineTestTransport(state: .rateLimited), OfflineTestTransport(state: .challenge),
            OfflineTestTransport(state: .unknown), OfflineTestTransport(state: .waiting), OfflineTestTransport(state: .scanned),
            OfflineTestTransport(state: .confirmed(access: ["fixture-access"], refresh: [], deviceID: "fixture-device")),
            OfflineTestTransport(state: .confirmed(access: ["fixture-access", "other"], refresh: ["fixture-refresh"], deviceID: "fixture-device")),
            OfflineTestTransport(state: .confirmed(access: ["fixture-access"], refresh: ["fixture-refresh"], deviceID: " ")),
            OfflineTestTransport(state: confirmed, mismatch: true),
            OfflineTestTransport(state: confirmed, identitiesMatch: false),
            OfflineTestTransport(state: confirmed, emptyIdentity: true),
        ]
        for transport in transports {
            try await withStore { _, store in
                let clock = OfflineTestClock()
                let login = QRLogin(transport: transport, now: { clock.now }, sleep: { clock.advance($0) })
                do {
                    try await login.run(store: store, presentation: OfflineTestDisplay(), conditionalStore: store)
                    Issue.record("Invalid response established a session")
                } catch {}
                let snapshot = try store.sessionSnapshot()
                #expect(snapshot.generation == 0)
                if snapshot.credentials != nil { Issue.record("Rejected login saved credentials") }
            }
        }
    }

    @Test("Cancelled login leaves the isolated session empty")
    func cancelled() async throws {
        try await withStore { _, store in
            let task = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                try await OfflineLogin.run(store: store)
            }
            do { try await task.value; Issue.record("Cancelled login succeeded") } catch {}
            let snapshot = try store.sessionSnapshot()
            #expect(snapshot.generation == 0)
            if snapshot.credentials != nil { Issue.record("Cancelled login saved credentials") }
        }
    }

    @Test("Generation rejects stale commits and an existing session")
    func generationAndLogout() async throws {
        try await withStore { _, store in
            let initial = try store.snapshot()
            try store.clear()
            let credentials = StoredCredentials(accessToken: "fixture-access", refreshToken: "fixture-refresh", deviceId: "fixture-device", savedAt: "2026-01-01T00:00:00Z")
            #expect(try !store.commit(credentials, ifRevisionIs: initial.revision))
            #expect(try store.sessionSnapshot().generation == 1)
            try await OfflineLogin.run(store: store)
            do { try await OfflineLogin.run(store: store); Issue.record("Existing session replaced") } catch {}
            #expect(try store.sessionSnapshot().generation == 2)
            try store.clear()
            #expect(try store.sessionSnapshot().generation == 3)
            if try store.sessionSnapshot().credentials != nil { Issue.record("Logout retained credentials") }
        }
    }

    @Test("Save failure and unknown result never report a successful session")
    func saveFaults() async throws {
        for fault in [OfflineSessionStore.SaveFault.before, .after] {
            try await withStore { root, _ in
                let faulty = OfflineSessionStore(root: root, saveFault: fault)
                let result = await CLI.runAsync(["auth", "login", "--offline", "--format", "json"], offlineLogin: {
                    try await OfflineLoginInvocation.run(store: faulty)
                })
                #expect(result.exitCode == 1)
                let output = try #require(JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: String])
                switch fault {
                case .before:
                    if output["code"] != "AUTH_SAVE_FAILED" { Issue.record("Incorrect save failure code") }
                case .after:
                    if output["code"] != "AUTH_COMMIT_UNKNOWN" { Issue.record("Incorrect unknown-commit code") }
                case .none: Issue.record("Unexpected fault")
                }
                let snapshot = try OfflineSessionStore(root: root).sessionSnapshot()
                switch fault {
                case .before:
                    #expect(snapshot.generation == 0)
                    if snapshot.credentials != nil { Issue.record("Failed save changed credentials") }
                case .after:
                    #expect(snapshot.generation == 1)
                    if snapshot.credentials == nil { Issue.record("Unknown save did not reach the injected boundary") }
                case .none: Issue.record("Unexpected fault")
                }
            }
        }
    }
}
