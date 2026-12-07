import Foundation
import Security
import Testing
@testable import XiaoyuzhouExporterCore

struct QRLoginTests {
    @Test("XIAO-13: injected QR command rejects SMS flags and never starts a session", arguments: [
        ["--qr", "--use-app-code"], ["--area-code", "+86", "--qr"],
    ])
    func mutuallyExclusive(flags: [String]) async {
        let run = QRJourney(replies: [])
        let exitCode = await run.cli.run(arguments: ["xyz-export", "login"] + flags)
        #expect(exitCode == 2)
        #expect(run.io.stderrText.contains("cannot be combined"))
        #expect(await run.wire.events.isEmpty)
    }

    @Test("XIAO-13: QR saves once after explicit confirmation and matching identities")
    func confirmAndSave() async throws {
        let run = QRJourney(replies: [.waiting, .scanned, .confirmed], canReplace: true)
        try run.store.save(previous)
        let exitCode = await run.execute()
        #expect(exitCode == 0)
        #expect(await run.wire.events == [.create, .poll, .poll, .poll, .web, .listener])
        #expect(await run.wire.pollOffsets == [.seconds(2), .seconds(4), .seconds(6)])
        #expect(await run.wire.pollCredentials == [previous, previous, previous])
        #expect(await run.wire.accessArguments == ["qr-access", "qr-access"])
        #expect(run.presentation.events == [.show, .replace, .clear])
        #expect(try run.store.load() == StoredCredentials(accessToken: "qr-access", refreshToken: "qr-refresh",
                                                        deviceId: "test-client-binding", savedAt: "1970-01-01T00:00:00.000Z"))
        #expect(run.io.stdoutText.contains("credentials saved"))
        #expect(!run.io.stdoutText.contains("qr-access"))
        #expect(run.io.stderrText.isEmpty)
    }

    @Test("XIAO-13: rejected QR sessions leave the existing credential bytes intact", arguments: [
        Rejection(replies: [.used], reason: "used"),
        Rejection(replies: [.expired], reason: "expired"),
        Rejection(replies: [.rateLimited], reason: "rateLimited"),
        Rejection(replies: [.challenge], reason: "challenge"),
        Rejection(replies: [.unknown], reason: "unexpectedState"),
        Rejection(replies: [.stale], reason: "stale"),
        Rejection(replies: [.partial], reason: "invalidSession"),
        Rejection(replies: [.conflict], reason: "invalidSession"),
        Rejection(replies: [.confirmed], listener: "different-listener", reason: "identityMismatch"),
        Rejection(replies: [.confirmed], reason: "replacementDeclined"),
    ])
    func rejectsInvalidSessions(_ rejection: Rejection) async throws {
        let run = QRJourney(replies: rejection.replies, listener: rejection.listener)
        try run.store.save(previous)
        let bytes = run.secItem.rawStoredData()
        let exitCode = await run.execute()
        #expect(exitCode == 1)
        #expect(run.io.stderrText == "Error: QR login stopped (\(rejection.reason))\n")
        #expect(run.io.stdoutText.isEmpty)
        let identityReads: [QRWire.Event] = rejection.replies == [.confirmed] ? [.web, .listener] : []
        #expect(await run.wire.events == [.create, .poll] + identityReads)
        #expect(run.presentation.events.last == .clear)
        #expect(run.secItem.rawStoredData() == bytes)
    }

    @Test("XIAO-13: late QR replies after cancellation or deadline cannot write credentials", arguments: [true, false])
    func lateReply(cancelled: Bool) async throws {
        let gate = Pause()
        let run = QRJourney(replies: [.confirmed], canReplace: true, pause: gate,
                            pauseAt: cancelled ? .poll : .listener)
        try run.store.save(previous)
        let task = Task { await run.execute() }
        await gate.waitForArrival()
        if cancelled {
            let busy = await run.execute()
            #expect(busy == 1)
            task.cancel()
        } else {
            run.time.advance(by: .seconds(30))
        }
        await gate.release()
        let exitCode = await task.value
        #expect(exitCode == 1)
        #expect(await run.wire.events == (cancelled ? [.create, .poll] : [.create, .poll, .web, .listener]))
        #expect(run.presentation.events == [.show, .clear])
        #expect(try run.store.load() == previous)
        #expect(run.io.stdoutText.isEmpty)
        #expect(run.io.stderrText.contains(cancelled ? "login cancelled" : "QR login stopped (expired)"))
    }

    @Test("XIAO-13: QR does not poll if display fails and does not report success if storage fails", arguments: [true, false])
    func localFailure(displayFails: Bool) async throws {
        let run = QRJourney(replies: [.confirmed], canReplace: true, displayFails: displayFails)
        try run.store.save(previous)
        if !displayFails { run.secItem.forcedSaveStatus = errSecIO }
        let exitCode = await run.execute()
        #expect(exitCode == 1)
        #expect(run.io.stdoutText.isEmpty)
        #expect(await run.wire.events == (displayFails ? [.create] : [.create, .poll, .web, .listener]))
        #expect(run.presentation.events.last == .clear)
        #expect(try run.store.load() == previous)
    }

    struct Rejection: Sendable {
        let replies: [QRWire.Reading]
        var listener = "redacted-account-1"
        let reason: String
    }
}

private final class QRJourney: Sendable {
    let io = FakeTerminalIO()
    let secItem = FakeSecItemClient()
    let time = ManualTime()
    let store: KeychainCredentialStore
    let wire: QRWire
    let presentation: Presentation
    let cli: ExporterCLI

    init(replies: [QRWire.Reading], listener: String = "redacted-account-1", canReplace: Bool = false,
         displayFails: Bool = false, pause: Pause? = nil, pauseAt: QRWire.Event? = nil) {
        store = KeychainCredentialStore(operations: secItem)
        wire = QRWire(replies: replies, listener: listener, store: store, time: time, pause: pause, pauseAt: pauseAt)
        presentation = Presentation(canReplace: canReplace, displayFails: displayFails)
        let time = time
        let login = QRLogin(transport: wire, now: { time.now }, sleep: { time.advance(to: $0) },
                            wallClock: { Date(timeIntervalSince1970: 0) })
        cli = ExporterCLI(io: io, transport: UnexpectedSMS(), credentialStore: store, qr: (login, presentation))
    }

    func execute() async -> Int32 { await cli.run(arguments: ["xyz-export", "login", "--qr"]) }
}

actor QRWire: QRLoginTransport {
    enum Event: Sendable { case create, poll, web, listener }
    enum Reading: Sendable { case waiting, scanned, used, expired, rateLimited, challenge, unknown, stale, partial, conflict, confirmed }
    private(set) var events: [Event] = []
    private(set) var pollOffsets: [Duration] = []
    private(set) var pollCredentials: [StoredCredentials?] = []
    private(set) var accessArguments: [String] = []
    private var replies: [Reading]
    private let listener: String
    private let store: CredentialStore
    private let time: ManualTime
    private let pause: Pause?
    private let pauseAt: Event?

    fileprivate init(replies: [Reading], listener: String, store: CredentialStore, time: ManualTime, pause: Pause?, pauseAt: Event?) {
        self.replies = replies
        self.listener = listener
        self.store = store
        self.time = time
        self.pause = pause
        self.pauseAt = pauseAt
    }

    func create() async throws -> QRLogin.Ticket {
        events.append(.create)
        return QRLogin.Ticket(sessionID: "local-qr-1", payload: Data("https://example.org/qr/local-qr-1".utf8),
                              expiresIn: .seconds(20), minimumPollInterval: .seconds(2))
    }

    func poll(sessionID: String) async throws -> QRLogin.Reply {
        events.append(.poll)
        pollOffsets.append(time.elapsed)
        pollCredentials.append(try store.load())
        if pauseAt == .poll { await pause?.arrive() }
        let reading = replies.isEmpty ? .unknown : replies.removeFirst()
        let state: QRLogin.State = switch reading {
        case .waiting: .waiting
        case .scanned: .scanned
        case .used: .used
        case .expired: .expired
        case .rateLimited: .rateLimited
        case .challenge: .challenge
        case .unknown: .unknown
        case .partial: .confirmed(access: ["qr-access"], refresh: [], deviceID: "test-client-binding")
        case .conflict: .confirmed(access: ["qr-access", "conflicting"], refresh: ["qr-refresh"], deviceID: "test-client-binding")
        case .stale, .confirmed: .confirmed(access: ["qr-access"], refresh: ["qr-refresh"], deviceID: "test-client-binding")
        }
        return QRLogin.Reply(sessionID: reading == .stale ? "previous-qr-session" : sessionID, state: state)
    }

    func webIdentity(accessToken: String) async throws -> String {
        events.append(.web)
        accessArguments.append(accessToken)
        return "redacted-account-1"
    }

    func listenerIdentity(accessToken: String) async throws -> String {
        events.append(.listener)
        accessArguments.append(accessToken)
        if pauseAt == .listener { await pause?.arrive() }
        return listener
    }
}

private final class ManualTime: @unchecked Sendable {
    private let lock = NSLock()
    private let start: ContinuousClock.Instant = .now
    private lazy var instant = start
    var now: ContinuousClock.Instant { lock.withLock { instant } }
    var elapsed: Duration { start.duration(to: now) }
    func advance(to value: ContinuousClock.Instant) { lock.withLock { instant = value } }
    func advance(by duration: Duration) { lock.withLock { instant = instant.advanced(by: duration) } }
}

private actor Pause {
    private var parked: CheckedContinuation<Void, Never>?
    private var observer: CheckedContinuation<Void, Never>?

    func arrive() async {
        await withCheckedContinuation {
            parked = $0
            observer?.resume()
            observer = nil
        }
    }

    func waitForArrival() async {
        if parked == nil { await withCheckedContinuation { observer = $0 } }
    }

    func release() {
        parked?.resume()
        parked = nil
    }
}

private struct UnexpectedSMS: HTTPTransport {
    func send(operation: AllowedOperation, headers: [String: String], body: Data?) async throws -> HTTPResponseData {
        Issue.record("QR attempted an SMS/export operation: \(operation.rawValue)")
        throw URLError(.unsupportedURL)
    }
}

private final class Presentation: QRLoginPresentation, @unchecked Sendable {
    enum Event { case show, replace, clear }
    private let lock = NSLock()
    private let canReplace: Bool
    private let displayFails: Bool
    private var recorded: [Event] = []
    var events: [Event] { lock.withLock { recorded } }

    init(canReplace: Bool, displayFails: Bool) {
        self.canReplace = canReplace
        self.displayFails = displayFails
    }

    func show(payload: Data) throws {
        lock.withLock { recorded.append(.show) }
        if displayFails { throw CocoaError(.fileWriteUnknown) }
    }

    func clear() { lock.withLock { recorded.append(.clear) } }

    func confirmReplacement() async -> Bool {
        lock.withLock { recorded.append(.replace) }
        return canReplace
    }
}

private let previous = StoredCredentials(accessToken: "previous-access", refreshToken: "previous-refresh", deviceId: "previous-device",
                                         savedAt: "2026-12-07T00:00:00Z")
