import Darwin
import Foundation
@_spi(OfflineSessionTesting) import XiaoyuzhouExporterCore

private let session = StoredCredentials(accessToken: "synthetic-access", refreshToken: "synthetic-refresh", deviceId: "synthetic-device", savedAt: "2026-01-01T00:00:00Z")

private struct Record: Codable {
    var generation: UInt64
    var credentials: StoredCredentials?
    var claim: String?
}

private enum ProbeError: Error { case io, stale }

private final class Store: CredentialStore, RefreshClaimStore, @unchecked Sendable {
    let root: URL
    let commitFailure: String?
    init(_ root: URL, commitFailure: String? = nil) { self.root = root; self.commitFailure = commitFailure }

    private func locked<T>(_ body: (inout Record) throws -> T) throws -> T {
        let fd = open(root.appendingPathComponent("lock").path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { throw ProbeError.io }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw ProbeError.io }
        defer { flock(fd, LOCK_UN) }
        let state = root.appendingPathComponent("state.json")
        var record = try JSONDecoder().decode(Record.self, from: Data(contentsOf: state))
        let result = try body(&record)
        return result
    }

    private func persist(_ record: Record) throws {
        let path = root.appendingPathComponent("state.json")
        let temporary = root.appendingPathComponent("state.tmp")
        let data = try JSONEncoder().encode(record)
        try data.write(to: temporary)
        let fd = open(temporary.path, O_RDONLY)
        guard fd >= 0 else { throw ProbeError.io }
        let synced = fsync(fd)
        close(fd)
        guard synced == 0, rename(temporary.path, path.path) == 0 else { throw ProbeError.io }
        let directory = open(root.path, O_RDONLY)
        guard directory >= 0 else { throw ProbeError.io }
        let directorySynced = fsync(directory)
        close(directory)
        guard directorySynced == 0 else { throw ProbeError.io }
    }

    func load() throws -> StoredCredentials? { try locked { $0.credentials } }
    func save(_ credentials: StoredCredentials) throws { throw ProbeError.io }
    func clear() throws {
        try locked { record in
            record.generation += 1
            record.credentials = nil
            record.claim = nil
            try persist(record)
        }
    }
    func claim(_ credentials: StoredCredentials, generation: UInt64) throws -> String? {
        try locked { record in
            guard record.generation == generation, record.credentials == credentials, record.claim == nil else { return nil }
            let claim = UUID().uuidString
            record.claim = claim
            try persist(record)
            return claim
        }
    }
    func relogin() throws {
        try locked { record in
            record.generation += 1
            record.credentials = session
            record.claim = nil
            try persist(record)
        }
    }
    func commit(_ credentials: StoredCredentials, replacing original: StoredCredentials, generation: UInt64, claim: String) throws {
        try locked { record in
            guard record.generation == generation, record.credentials == original, record.claim == claim else { throw ProbeError.stale }
            if commitFailure == "before" { throw ProbeError.io }
            record.generation += 1
            record.credentials = credentials
            record.claim = nil
            try persist(record)
            if commitFailure == "after" { throw ProbeError.io }
        }
    }
}

private actor FixtureTransport: HTTPTransport {
    let root: URL
    let mode: String
    private var refreshed = false
    init(root: URL, mode: String) { self.root = root; self.mode = mode }
    func send(operation: AllowedOperation, headers: [String: String], body: Data?) async throws -> HTTPResponseData {
        if operation == .refreshToken {
            let path = root.appendingPathComponent("calls").path
            let fd = open(path, O_CREAT | O_WRONLY | O_APPEND, 0o600)
            guard fd >= 0 else { throw ProbeError.io }
            let bytes = Array("refresh\n".utf8)
            let count = bytes.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            guard count == bytes.count, fsync(fd) == 0 else { close(fd); throw ProbeError.io }
            close(fd)
            if mode == "crash" { _exit(23) }
            if mode == "hold" {
                try FileHandle.standardOutput.write(contentsOf: Data("claimed\n".utf8))
                guard try FileHandle.standardInput.read(upToCount: 1)?.count == 1 else { throw ProbeError.io }
            }
            refreshed = true
            return HTTPResponseData(statusCode: 200, headers: ["x-jike-access-token": "synthetic-new-access", "x-jike-refresh-token": "synthetic-new-refresh"], body: Data())
        }
        if mode == "hold-read" && !refreshed {
            try FileHandle.standardOutput.write(contentsOf: Data("snapshot\n".utf8))
            guard try FileHandle.standardInput.read(upToCount: 1)?.count == 1 else { throw ProbeError.io }
        }
        let path = root.appendingPathComponent("reads").path
        let fd = open(path, O_CREAT | O_WRONLY | O_APPEND, 0o600)
        guard fd >= 0 else { throw ProbeError.io }
        let bytes = Array("read\n".utf8)
        let count = bytes.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        close(fd)
        guard count == bytes.count else { throw ProbeError.io }
        return HTTPResponseData(statusCode: refreshed ? 200 : 401, headers: [:], body: Data("{}".utf8))
    }
}

@main struct RefreshProbe {
    static func main() async throws {
        let args = CommandLine.arguments
        let root = URL(fileURLWithPath: args[2], isDirectory: true)
        if args[1] == "init" {
            let record = Record(generation: 7, credentials: session, claim: nil)
            try JSONEncoder().encode(record).write(to: root.appendingPathComponent("state.json"))
            return
        }
        let mode = args[1]
        let failure = mode == "savefail" ? "before" : (mode == "saveunknown" ? "after" : nil)
        let store = Store(root, commitFailure: failure)
        if mode == "logout" { try store.clear(); return }
        if mode == "relogin" { try store.relogin(); return }
        let client = XiaoyuzhouClient(transport: FixtureTransport(root: root, mode: mode), credentialStore: store, refreshClaimStore: store, refreshGeneration: 7)
        var current = session
        do {
            _ = try await client.performRead(operation: .subscriptions, payload: [:], credentials: &current)
            print("saved")
        } catch ExporterError.refreshFailed {
            print("refused")
        } catch {
            print("failed")
        }
    }
}
