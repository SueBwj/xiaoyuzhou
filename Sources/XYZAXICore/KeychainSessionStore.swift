import CryptoKit
import Darwin
import Foundation
import Security
import XiaoyuzhouExporterCore

/// Resolves and validates the macOS Keychain service name for `xyz-axi`.
/// Supports `XYZ_AXI_KEYCHAIN_SERVICE` for isolated live-testing without overwriting
/// any default Keychain item.
public enum KeychainConfiguration {
    public static let defaultService = "com.suebwj.xiaoyuzhou.axi"
    public static let defaultAccount = "personal-axi"
    public static let serviceEnvVar = "XYZ_AXI_KEYCHAIN_SERVICE"

    public static func resolveService(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> String {
        guard let raw = environment[serviceEnvVar] else {
            return defaultService
        }
        guard isValidServiceName(raw) else {
            throw ExporterError.invalidArguments("\(serviceEnvVar) must be 1-128 ASCII characters from [A-Za-z0-9._-]")
        }
        return raw
    }

    public static func isValidServiceName(_ value: String) -> Bool {
        guard !value.isEmpty, value.utf8.count <= 128 else { return false }
        return value.range(of: "^[A-Za-z0-9._-]+$", options: .regularExpression) != nil
    }

    public static func defaultCoordinationDirectory(
        service: String,
        account: String = defaultAccount,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        let homePath: String
        if let envHome = environment["HOME"], !envHome.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            homePath = envHome
        } else {
            homePath = NSHomeDirectory()
        }
        let digest = SHA256.hash(data: Data("\(service)\0\(account)".utf8))
        let folder = digest.prefix(16).map { String(format: "%02x", $0) }.joined()
        return URL(fileURLWithPath: homePath, isDirectory: true)
            .appendingPathComponent("Library/Application Support/xyz-axi/sessions", isDirectory: true)
            .appendingPathComponent(folder, isDirectory: true)
    }
}

/// Coordinates cross-process session generations and 401 refresh claims while storing
/// tokens exclusively inside a dedicated non-synchronizable macOS Keychain item.
/// Only `{ generation, claim }` metadata is persisted to the private 0600 coordination file;
/// no access token, refresh token, or device ID is ever written to disk.
public final class KeychainSessionCoordinator: CredentialStore, QRConditionalCredentialStore, RefreshClaimStore, @unchecked Sendable {
    public struct Snapshot: Sendable, Equatable {
        public let generation: UInt64
        public let credentials: StoredCredentials?
    }

    public enum SaveFault: Sendable {
        case none
        case beforeCommit
        case afterKeychainSave
    }

    private struct CoordinationRecord: Codable {
        var generation: UInt64
        var claim: String?
    }

    public let service: String
    public let account: String
    private let keychainOperations: KeychainItemOperations
    private let keychainStore: KeychainCredentialStore
    private let coordinationDirectory: URL
    private let saveFault: SaveFault

    public init(
        service: String = KeychainConfiguration.defaultService,
        account: String = KeychainConfiguration.defaultAccount,
        operations: KeychainItemOperations = SystemKeychainOperations(),
        coordinationDirectory: URL? = nil,
        saveFault: SaveFault = .none
    ) {
        self.service = service
        self.account = account
        self.keychainOperations = operations
        self.keychainStore = KeychainCredentialStore(
            service: service,
            account: account,
            operations: operations
        )
        self.coordinationDirectory = coordinationDirectory
            ?? KeychainConfiguration.defaultCoordinationDirectory(service: service, account: account)
        self.saveFault = saveFault
    }

    public func load() throws -> StoredCredentials? {
        try sessionSnapshot().credentials
    }

    public func save(_ credentials: StoredCredentials) throws {
        try withLock { record in
            guard record.generation < UInt64.max else {
                throw ExporterError.credentialSaveFailed(status: Int(errSecInternalError))
            }
            if case .beforeCommit = saveFault {
                throw ExporterError.credentialSaveFailed(status: Int(errSecIO))
            }
            try keychainStore.save(credentials)
            if case .afterKeychainSave = saveFault {
                throw ExporterError.credentialSaveFailed(status: Int(errSecIO))
            }
            record.generation += 1
            record.claim = nil
            try persistCoordinationRecord(record)
        }
    }

    public func clear() throws {
        _ = try clearSession()
    }

    @discardableResult
    public func clearSession() throws -> Bool {
        try withLock { record in
            guard record.generation < UInt64.max else {
                throw ExporterError.credentialSaveFailed(status: Int(errSecInternalError))
            }
            let existed = try keychainItemExists()
            try keychainStore.clear()
            record.generation += 1
            record.claim = nil
            try persistCoordinationRecord(record)
            return existed
        }
    }

    public func sessionSnapshot() throws -> Snapshot {
        try withLock { record in
            let creds = try keychainStore.load()
            return Snapshot(generation: record.generation, credentials: creds)
        }
    }

    public func snapshot() throws -> QRSessionSnapshot {
        let snap = try sessionSnapshot()
        return QRSessionSnapshot(revision: String(snap.generation), credentials: snap.credentials)
    }

    public func commit(_ credentials: StoredCredentials, ifRevisionIs revision: String) throws -> Bool {
        try withLock { record in
            guard String(record.generation) == revision,
                  record.generation < UInt64.max else {
                return false
            }
            if case .beforeCommit = saveFault {
                throw ExporterError.credentialSaveFailed(status: Int(errSecIO))
            }
            try keychainStore.save(credentials)
            if case .afterKeychainSave = saveFault {
                throw ExporterError.credentialSaveFailed(status: Int(errSecIO))
            }
            record.generation += 1
            record.claim = nil
            try persistCoordinationRecord(record)
            return true
        }
    }

    public func claim(_ credentials: StoredCredentials, generation: UInt64) throws -> String? {
        try withLock { record in
            guard record.generation == generation,
                  record.claim == nil,
                  try keychainStore.load() == credentials else {
                return nil
            }
            let claimID = UUID().uuidString
            record.claim = claimID
            try persistCoordinationRecord(record)
            return claimID
        }
    }

    public func commit(
        _ credentials: StoredCredentials,
        replacing original: StoredCredentials,
        generation: UInt64,
        claim: String
    ) throws {
        try withLock { record in
            guard record.generation == generation,
                  record.claim == claim,
                  try keychainStore.load() == original,
                  record.generation < UInt64.max else {
                throw ExporterError.refreshFailed(operation: XYZAXIOperation.refreshToken.rawValue, status: nil)
            }
            if case .beforeCommit = saveFault {
                throw ExporterError.credentialSaveFailed(status: Int(errSecIO))
            }
            try keychainStore.save(credentials)
            if case .afterKeychainSave = saveFault {
                throw ExporterError.credentialSaveFailed(status: Int(errSecIO))
            }
            record.generation += 1
            record.claim = nil
            try persistCoordinationRecord(record)
        }
    }

    private func keychainItemExists() throws -> Bool {
        let (status, _) = keychainOperations.copyMatching(keychainStore.baseQuery())
        if status == errSecItemNotFound {
            return false
        }
        if status == errSecSuccess {
            return true
        }
        throw ExporterError.credentialUnreadable(reason: "keychain_status", status: Int(status))
    }

    private func withLock<T>(_ body: (inout CoordinationRecord) throws -> T) throws -> T {
        do {
            try FileManager.default.createDirectory(
                at: coordinationDirectory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            throw ExporterError.credentialUnreadable(reason: "coordination_directory_unavailable", status: nil)
        }

        let lockPath = coordinationDirectory.appendingPathComponent("lock").path
        let fd = open(lockPath, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            throw ExporterError.credentialUnreadable(reason: "coordination_lock_failed", status: nil)
        }
        defer { close(fd) }
        while flock(fd, LOCK_EX) != 0 {
            if errno != EINTR {
                throw ExporterError.credentialUnreadable(reason: "coordination_lock_failed", status: nil)
            }
        }
        defer { flock(fd, LOCK_UN) }

        var record = try loadOrInitializeCoordinationRecord()
        return try body(&record)
    }

    private func loadOrInitializeCoordinationRecord() throws -> CoordinationRecord {
        let stateURL = coordinationDirectory.appendingPathComponent("state")
        let fd = open(stateURL.path, O_RDONLY | O_NOFOLLOW)
        if fd < 0 {
            if errno == ENOENT {
                let initial = CoordinationRecord(generation: 0, claim: nil)
                try persistCoordinationRecord(initial)
                return initial
            }
            throw ExporterError.credentialUnreadable(reason: "coordination_state_unreadable", status: nil)
        }
        defer { close(fd) }

        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = read(fd, &buffer, buffer.count)
            if count == 0 { break }
            if count < 0 {
                if errno == EINTR { continue }
                throw ExporterError.credentialUnreadable(reason: "coordination_state_unreadable", status: nil)
            }
            data.append(contentsOf: buffer.prefix(count))
            guard data.count <= 64 * 1024 else {
                throw ExporterError.credentialUnreadable(reason: "coordination_state_oversized", status: nil)
            }
        }

        do {
            return try JSONDecoder().decode(CoordinationRecord.self, from: data)
        } catch {
            throw ExporterError.credentialUnreadable(reason: "coordination_state_corrupt", status: nil)
        }
    }

    private func persistCoordinationRecord(_ record: CoordinationRecord) throws {
        let bytes: Data
        do {
            bytes = try JSONEncoder().encode(record)
        } catch {
            throw ExporterError.credentialSaveFailed(status: Int(errSecInternalError))
        }

        let tempPath = coordinationDirectory.appendingPathComponent("pending-\(UUID().uuidString)").path
        let fd = open(tempPath, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            throw ExporterError.credentialSaveFailed(status: Int(errSecIO))
        }
        defer {
            close(fd)
            unlink(tempPath)
        }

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
        guard written, fsync(fd) == 0 else {
            throw ExporterError.credentialSaveFailed(status: Int(errSecIO))
        }

        let statePath = coordinationDirectory.appendingPathComponent("state").path
        guard rename(tempPath, statePath) == 0 else {
            throw ExporterError.credentialSaveFailed(status: Int(errSecIO))
        }

        let dirFD = open(coordinationDirectory.path, O_RDONLY)
        guard dirFD >= 0 else {
            throw ExporterError.credentialSaveFailed(status: Int(errSecIO))
        }
        defer { close(dirFD) }
        guard fsync(dirFD) == 0 else {
            throw ExporterError.credentialSaveFailed(status: Int(errSecIO))
        }
    }
}
