import Darwin
import Foundation

// This store is restricted to synthetic sessions; it is not a Keychain replacement.
@_spi(OfflineSessionTesting)
public final class OfflineSessionStore: CredentialStore, QRConditionalCredentialStore, RefreshClaimStore, @unchecked Sendable {
    @_spi(OfflineSessionTesting)
    public struct Snapshot: Sendable {
        public let generation: UInt64
        public let credentials: StoredCredentials?
    }

    private struct Record: Codable {
        var generation: UInt64 = 0
        var credentials: StoredCredentials?
        var claim: String?
    }

    @_spi(OfflineSessionTesting)
    public enum Failure: Error { case io, commitUnknown, stale, existing }

    @_spi(OfflineSessionTesting)
    public enum SaveFault: Sendable { case none, before, after }

    private let root: URL
    private let saveFault: SaveFault
    @_spi(OfflineSessionTesting)
    public init(root: URL, saveFault: SaveFault = .none) {
        self.root = root
        self.saveFault = saveFault
    }

    private func locked<T>(_ body: (inout Record) throws -> T) throws -> T {
        let fd = open(root.appendingPathComponent("lock").path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw Failure.io }
        defer { close(fd) }
        while flock(fd, LOCK_EX) != 0 { if errno != EINTR { throw Failure.io } }
        defer { flock(fd, LOCK_UN) }
        let path = root.appendingPathComponent("state")
        let data: Data
        do { data = try Data(contentsOf: path) } catch { throw Failure.io }
        var record: Record
        do { record = try JSONDecoder().decode(Record.self, from: data) } catch { throw Failure.io }
        return try body(&record)
    }

    private func persist(_ record: Record, injectFault: Bool = true) throws {
        if injectFault, case .before = saveFault { throw Failure.io }
        let bytes: Data
        do { bytes = try JSONEncoder().encode(record) } catch { throw Failure.io }
        let temporary = root.appendingPathComponent("pending-\(UUID().uuidString)").path
        let fd = open(temporary, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw Failure.io }
        defer { close(fd); unlink(temporary) }
        let written = bytes.withUnsafeBytes { buffer -> Bool in
            var offset = 0
            while offset < buffer.count {
                let count = write(fd, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
                if count < 0 && errno == EINTR { continue }
                if count <= 0 { return false }
                offset += count
            }
            return true
        }
        guard written, fsync(fd) == 0 else { throw Failure.io }
        guard rename(temporary, root.appendingPathComponent("state").path) == 0 else { throw Failure.io }
        if injectFault, case .after = saveFault { throw Failure.commitUnknown }
        let directory = open(root.path, O_RDONLY)
        guard directory >= 0 else { throw Failure.commitUnknown }
        defer { close(directory) }
        guard fsync(directory) == 0 else { throw Failure.commitUnknown }
    }

    @_spi(OfflineSessionTesting)
    public func initialize() throws {
        let fd = open(root.appendingPathComponent("lock").path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw Failure.io }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw Failure.io }
        defer { flock(fd, LOCK_UN) }
        let state = root.appendingPathComponent("state").path
        let stateFD = open(state, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
        guard stateFD >= 0 else { throw Failure.io }
        defer { close(stateFD) }
        let data = try JSONEncoder().encode(Record())
        let success = data.withUnsafeBytes { write(stateFD, $0.baseAddress, $0.count) == $0.count }
        guard success, fsync(stateFD) == 0 else { throw Failure.io }
    }

    @_spi(OfflineSessionTesting)
    public func sessionSnapshot() throws -> Snapshot {
        try locked { Snapshot(generation: $0.generation, credentials: $0.credentials) }
    }

    public func snapshot() throws -> QRSessionSnapshot {
        let snapshot = try sessionSnapshot()
        guard snapshot.credentials == nil else { throw Failure.existing }
        return QRSessionSnapshot(revision: String(snapshot.generation), credentials: nil)
    }

    public func commit(_ credentials: StoredCredentials, ifRevisionIs revision: String) throws -> Bool {
        try locked { record in
            guard String(record.generation) == revision, record.credentials == nil,
                  record.generation < UInt64.max else { return false }
            record.generation += 1
            record.credentials = credentials
            record.claim = nil
            try persist(record)
            return true
        }
    }

    public func load() throws -> StoredCredentials? { try sessionSnapshot().credentials }
    public func save(_ credentials: StoredCredentials) throws { throw Failure.io }
    public func clear() throws {
        try locked { record in
            guard record.generation < UInt64.max else { throw Failure.io }
            record.generation += 1
            record.credentials = nil
            record.claim = nil
            try persist(record)
        }
    }

    @_spi(OfflineSessionTesting)
    public func claim(_ credentials: StoredCredentials, generation: UInt64) throws -> String? {
        try locked { record in
            guard record.generation == generation, record.credentials == credentials, record.claim == nil else { return nil }
            let claim = UUID().uuidString
            record.claim = claim
            try persist(record, injectFault: false)
            return claim
        }
    }

    @_spi(OfflineSessionTesting)
    public func commit(_ credentials: StoredCredentials, replacing original: StoredCredentials, generation: UInt64, claim: String) throws {
        try locked { record in
            guard record.generation == generation, record.credentials == original, record.claim == claim,
                  record.generation < UInt64.max else { throw Failure.stale }
            record.generation += 1
            record.credentials = credentials
            record.claim = nil
            try persist(record)
        }
    }
}

private struct SyntheticQRTransport: QRLoginTransport {
    func create() async throws -> QRLogin.Ticket {
        .init(sessionID: "synthetic-challenge", payload: Data([1]), expiresIn: .seconds(120), minimumPollInterval: .seconds(1))
    }
    func poll(sessionID: String) async throws -> QRLogin.Reply {
        .init(sessionID: sessionID, state: .confirmed(access: ["synthetic-access"], refresh: ["synthetic-refresh"], deviceID: "synthetic-device"))
    }
    func webIdentity(accessToken: String) async throws -> String { "synthetic-identity" }
    func listenerIdentity(accessToken: String) async throws -> String { "synthetic-identity" }
}

private struct NoQRPresentation: QRLoginPresentation {
    func show(payload: Data) throws {}
    func clear() {}
    func confirmReplacement() async -> Bool { false }
}

private final class VirtualClock: @unchecked Sendable {
    private let lock = NSLock()
    private var instant = ContinuousClock.now
    var now: ContinuousClock.Instant { lock.withLock { instant } }
    func advance(_ value: ContinuousClock.Instant) { lock.withLock { instant = value } }
}

@_spi(OfflineSessionTesting)
public enum OfflineLogin {
    public static func run(store: OfflineSessionStore) async throws {
        let clock = VirtualClock()
        let login = QRLogin(transport: SyntheticQRTransport(), now: { clock.now }, sleep: { clock.advance($0) }, wallClock: { Date(timeIntervalSince1970: 0) })
        try await login.run(store: store, presentation: NoQRPresentation(), conditionalStore: store)
    }
}
