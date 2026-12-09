import Darwin
import Foundation
import Security
@testable import XiaoyuzhouExporterCore
@testable import XYZAXICore

private func emit(_ text: String) {
    FileHandle.standardOutput.write(Data((text + "\n").utf8))
}

/// File-backed KeychainItemOperations simulation so separate OS processes share one
/// simulated Keychain item inside `sandbox-exec` without touching macOS securityd.
private final class SharedMockKeychainOperations: KeychainItemOperations, @unchecked Sendable {
    private let root: URL
    init(root: URL) { self.root = root }

    private func withFileLock<T>(_ body: () throws -> T) rethrows -> T {
        let lockFD = open(root.appendingPathComponent("kc.lock").path, O_CREAT | O_RDWR, 0o600)
        precondition(lockFD >= 0)
        defer { close(lockFD) }
        while flock(lockFD, LOCK_EX) != 0 && errno == EINTR {}
        defer { flock(lockFD, LOCK_UN) }
        return try body()
    }

    private func loadMap() -> [String: String] {
        let path = root.appendingPathComponent("kc-items.json")
        guard let data = try? Data(contentsOf: path),
              let decoded = try? JSONDecoder().decode([String: String].self, from: data) else {
            return [:]
        }
        return decoded
    }

    private func saveMap(_ map: [String: String]) {
        let path = root.appendingPathComponent("kc-items.json")
        let data = try! JSONEncoder().encode(map)
        try! data.write(to: path, options: .atomic)
    }

    private func itemKey(_ query: [String: Any]) -> String? {
        guard (query[kSecClass as String] as? String) == (kSecClassGenericPassword as String),
              let sync = query[kSecAttrSynchronizable as String] as? Bool, sync == false,
              let service = query[kSecAttrService as String] as? String,
              let account = query[kSecAttrAccount as String] as? String else {
            return nil
        }
        return "\(service)::\(account)"
    }

    func copyMatching(_ query: [String: Any]) -> (status: OSStatus, result: AnyObject?) {
        withFileLock {
            guard let key = itemKey(query), let b64 = loadMap()[key], let data = Data(base64Encoded: b64) else {
                return (errSecItemNotFound, nil)
            }
            return (errSecSuccess, data as AnyObject)
        }
    }

    func add(_ attributes: [String: Any]) -> OSStatus {
        withFileLock {
            guard let key = itemKey(attributes), let data = attributes[kSecValueData as String] as? Data else {
                return errSecParam
            }
            var map = loadMap()
            if map[key] != nil { return errSecDuplicateItem }
            map[key] = data.base64EncodedString()
            saveMap(map)
            return errSecSuccess
        }
    }

    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus {
        withFileLock {
            guard let key = itemKey(query), let data = attributes[kSecValueData as String] as? Data else {
                return errSecParam
            }
            var map = loadMap()
            guard map[key] != nil else { return errSecItemNotFound }
            map[key] = data.base64EncodedString()
            saveMap(map)
            return errSecSuccess
        }
    }

    func delete(_ query: [String: Any]) -> OSStatus {
        withFileLock {
            guard let key = itemKey(query) else { return errSecParam }
            var map = loadMap()
            guard map.removeValue(forKey: key) != nil else { return errSecItemNotFound }
            saveMap(map)
            return errSecSuccess
        }
    }
}

private final class ProbeTerminalIO: TerminalIO, @unchecked Sendable {
    var hasPrivateTerminal: Bool { true }
    func writeStdout(_ text: String) {}
    func writeStderr(_ text: String) {}
    func readVisibleLine(prompt: String) -> String? { "y" }
    func readHiddenLine(prompt: String) -> String? { nil }
}

private actor ProbeTransport: XYZAXITransport {
    let root: URL
    let mode: String
    private var refreshed = false

    init(root: URL, mode: String) {
        self.root = root
        self.mode = mode
    }

    func send(operation: XYZAXIOperation, headers: [String: String], body: Data?) async throws -> HTTPResponseData {
        switch operation {
        case .qrCreate:
            let bytes = try JSONSerialization.data(withJSONObject: ["id": "probe-qr-1", "url": "https://h5.xiaoyuzhoufm.com/oauth?qrcode_id=probe-qr-1"])
            return HTTPResponseData(statusCode: 200, headers: [:], body: bytes)
        case .qrPoll:
            let bytes = try JSONSerialization.data(withJSONObject: ["status": "USED"])
            return HTTPResponseData(
                statusCode: 200,
                headers: ["x-jike-access-token": "probe-access-v1", "x-jike-refresh-token": "probe-refresh-v1"],
                body: bytes
            )
        case .webGetMe:
            let bytes = try JSONSerialization.data(withJSONObject: ["data": ["uid": "probe-uid-1"]])
            return HTTPResponseData(statusCode: 200, headers: [:], body: bytes)
        case .refreshToken:
            let callsPath = root.appendingPathComponent("refresh-calls").path
            let fd = open(callsPath, O_CREAT | O_WRONLY | O_APPEND, 0o600)
            precondition(fd >= 0)
            let line = Array("refresh\n".utf8)
            _ = line.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            fsync(fd)
            close(fd)
            if mode == "crash" { _exit(23) }
            if mode == "hold-refresh" {
                emit("claimed")
                guard readLine() == "continue" else {
                    throw ExporterError.transportFailure(operation: operation.rawValue, detail: "aborted")
                }
            }
            refreshed = true
            let bytes = try JSONSerialization.data(withJSONObject: ["success": true])
            return HTTPResponseData(
                statusCode: 200,
                headers: ["x-jike-access-token": "probe-access-v2", "x-jike-refresh-token": "probe-refresh-v2"],
                body: bytes
            )
        case .profileGet:
            if mode == "relogin-profile" || headers["x-jike-access-token"] == "probe-access-v2" {
                let bytes = try JSONSerialization.data(withJSONObject: ["data": ["uid": "probe-uid-1"]])
                return HTTPResponseData(statusCode: 200, headers: [:], body: bytes)
            }
            if headers["x-jike-access-token"] == "probe-access-v1" && (mode == "login" || mode == "ok" || mode == "hold-read") {
                if mode == "hold-read" {
                    emit("snapshot")
                    guard readLine() == "continue" else {
                        throw ExporterError.transportFailure(operation: operation.rawValue, detail: "aborted")
                    }
                    let bytes = try JSONSerialization.data(withJSONObject: ["code": 401])
                    return HTTPResponseData(statusCode: 401, headers: [:], body: bytes)
                }
                let bytes = try JSONSerialization.data(withJSONObject: ["data": ["uid": "probe-uid-1"]])
                return HTTPResponseData(statusCode: 200, headers: [:], body: bytes)
            }
            if refreshed {
                let bytes = try JSONSerialization.data(withJSONObject: ["data": ["uid": "probe-uid-1"]])
                return HTTPResponseData(statusCode: 200, headers: [:], body: bytes)
            }
            let bytes = try JSONSerialization.data(withJSONObject: ["code": 401])
            return HTTPResponseData(statusCode: 401, headers: [:], body: bytes)
        }
    }
}

private final class ProbeClock: @unchecked Sendable {
    private let lock = NSLock()
    private var instant = ContinuousClock.now
    var now: ContinuousClock.Instant { lock.withLock { instant } }
    func advance(to target: ContinuousClock.Instant) { lock.withLock { instant = target } }
}

@main struct KeychainHandoffProbe {
    static func main() async throws {
        let args = CommandLine.arguments
        let mode = args[1]
        let root = URL(fileURLWithPath: args[2], isDirectory: true)
        let coordDir = root.appendingPathComponent("coord", isDirectory: true)
        let clock = ProbeClock()
        let deps = AuthServiceDependencies(
            io: ProbeTerminalIO(),
            transport: ProbeTransport(root: root, mode: mode),
            keychainOperations: SharedMockKeychainOperations(root: root),
            coordinationDirectory: coordDir,
            environment: [KeychainConfiguration.serviceEnvVar: "com.suebwj.xiaoyuzhou.axi.probe"],
            deviceIdGenerator: { "PROBE-DEVICE-1" },
            clock: { Date(timeIntervalSince1970: 1_765_000_000) },
            monotonicNow: { clock.now },
            monotonicSleep: { clock.advance(to: $0) }
        )

        switch mode {
        case "login":
            let res = await CLI.runAsync(["auth", "login", "--format", "json"], dependencies: deps)
            emit("exit \(res.exitCode)")
            FileHandle.standardOutput.write(Data(res.output.utf8))
        case "logout":
            let res = await CLI.runAsync(["auth", "logout", "--format", "json"], dependencies: deps)
            emit("exit \(res.exitCode)")
            FileHandle.standardOutput.write(Data(res.output.utf8))
        default:
            let res = await CLI.runAsync(["auth", "status", "--format", "json"], dependencies: deps)
            emit("exit \(res.exitCode)")
            FileHandle.standardOutput.write(Data(res.output.utf8))
        }
    }
}
