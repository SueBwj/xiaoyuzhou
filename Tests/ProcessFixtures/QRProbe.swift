import Darwin
import Foundation
@testable import XiaoyuzhouExporterCore

struct Record: Codable {
    let generation: Int
    let credentials: StoredCredentials?
}

enum ProbeError: Error { case system, protocolMismatch }

func emit(_ message: String) {
    FileHandle.standardOutput.write(Data("\(message)\n".utf8))
}

struct Store: CredentialStore, QRConditionalCredentialStore {
    enum Gate: String { case afterSnapshot, beforeSave, none }
    let root: URL
    let gate: Gate
    let checked: Bool
    private let bookkeeping = Bookkeeping()

    final class Bookkeeping: @unchecked Sendable {
        struct State { var loads = 0; var generation: Int? }
        private let lock = NSLock()
        private var state = State()
        func withState<T>(_ body: (inout State) -> T) -> T {
            lock.withLock { body(&state) }
        }
    }

    func transaction<T>(_ body: (Record) throws -> T) throws -> T {
        let fd = Darwin.open(root.appendingPathComponent("state.lock").path, O_RDWR | O_CREAT, 0o600)
        guard fd >= 0 else { throw ProbeError.system }
        defer { _ = Darwin.close(fd) }
        while flock(fd, LOCK_EX) != 0 {
            guard errno == EINTR else { throw ProbeError.system }
        }
        let data = try Data(contentsOf: root.appendingPathComponent("state.json"))
        return try body(JSONDecoder().decode(Record.self, from: data))
    }

    func replace(_ record: Record) throws {
        try JSONEncoder().encode(record).write(to: root.appendingPathComponent("state.json"), options: .atomic)
    }

    func pause(at point: Gate) throws {
        guard gate == point,
              let observed = bookkeeping.withState({ $0.generation }) else {
            throw ProbeError.protocolMismatch
        }
        // Never park while holding the cross-process file lock.
        emit("ready \(point.rawValue) \(Darwin.getpid()) \(observed)")
        guard readLine() == "continue" else { throw ProbeError.protocolMismatch }
    }

    func load() throws -> StoredCredentials? { throw ProbeError.protocolMismatch }
    func save(_ credentials: StoredCredentials) throws { throw ProbeError.protocolMismatch }

    func clear() throws {
        try transaction { current in
            try replace(Record(generation: current.generation + 1, credentials: nil))
        }
    }

    func snapshot() throws -> QRSessionSnapshot {
        let record = try transaction { $0 }
        let count = bookkeeping.withState { state in
            state.loads += 1
            state.generation = record.generation
            return state.loads
        }
        if count == 1 && gate == .afterSnapshot { try pause(at: .afterSnapshot) }
        return QRSessionSnapshot(revision: String(record.generation), credentials: record.credentials)
    }

    func commit(_ credentials: StoredCredentials, ifRevisionIs revision: String) throws -> Bool {
        if gate == .beforeSave { try pause(at: .beforeSave) }
        return try transaction { current in
            if checked && String(current.generation) != revision { return false }
            try replace(Record(generation: current.generation + 1, credentials: credentials))
            return true
        }
    }
}

struct Wire: QRLoginTransport {
    func create() async throws -> QRLogin.Ticket {
        .init(sessionID: "synthetic-ticket", payload: Data([1]), expiresIn: .seconds(30), minimumPollInterval: .seconds(1))
    }
    func poll(sessionID: String) async throws -> QRLogin.Reply {
        guard sessionID == "synthetic-ticket" else { throw ProbeError.protocolMismatch }
        return .init(sessionID: sessionID, state: .confirmed(access: ["synthetic-new"], refresh: ["synthetic-refresh"], deviceID: "synthetic-device"))
    }
    func webIdentity(accessToken: String) async throws -> String {
        guard accessToken == "synthetic-new" else { throw ProbeError.protocolMismatch }
        return "synthetic-identity"
    }
    func listenerIdentity(accessToken: String) async throws -> String { try await webIdentity(accessToken: accessToken) }
}

struct Display: QRLoginPresentation {
    func show(payload: Data) throws {
        guard payload == Data([1]) else { throw ProbeError.protocolMismatch }
    }
    func clear() {}
    func confirmReplacement() async -> Bool { true }
}

final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var instant = ContinuousClock.now
    var now: ContinuousClock.Instant { lock.withLock { instant } }
    func advance(to value: ContinuousClock.Instant) { lock.withLock { instant = value } }
}

@main struct QRProbe {
    static func main() async throws {
        let args = CommandLine.arguments
        guard args.count >= 3 else { throw ProbeError.protocolMismatch }
        let root = URL(fileURLWithPath: args[2], isDirectory: true)
        switch args[1] {
        case "logout" where args.count == 3:
            try Store(root: root, gate: .none, checked: false).clear()
            emit("logout \(Darwin.getpid())")
        case "qr" where args.count == 5:
            guard let gate = Store.Gate(rawValue: args[3]), gate != .none,
                  ["checked", "unchecked"].contains(args[4]) else { throw ProbeError.protocolMismatch }
            let clock = Clock()
            let login = QRLogin(transport: Wire(), now: { clock.now }, sleep: { clock.advance(to: $0) },
                                wallClock: { Date(timeIntervalSince1970: 0) })
            do {
                let store = Store(root: root, gate: gate, checked: args[4] == "checked")
                try await login.run(store: store, presentation: Display(), conditionalStore: store)
                emit("result saved")
            } catch QRLogin.Failure.credentialsChanged {
                emit("result qr-credentials-changed")
            }
        default:
            throw ProbeError.protocolMismatch
        }
    }
}
