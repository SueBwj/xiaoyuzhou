import Darwin
import Foundation

public enum OfflineLoginInvocation {
    public enum Failure: String, Error {
        case saveFailed = "AUTH_SAVE_FAILED"
        case commitUnknown = "AUTH_COMMIT_UNKNOWN"
        case failed = "AUTH_FAILED"
    }

    @_spi(OfflineSessionTesting)
    public static func run(store: OfflineSessionStore) async throws {
        do {
            try await OfflineLogin.run(store: store)
        } catch OfflineSessionStore.Failure.commitUnknown {
            throw Failure.commitUnknown
        } catch OfflineSessionStore.Failure.io {
            throw Failure.saveFailed
        } catch {
            throw Failure.failed
        }
    }

    public static func run() async throws {
        var template = Array((NSTemporaryDirectory() + "xyz-offline-XXXXXXXX").utf8CString)
        guard let path = mkdtemp(&template) else { throw Failure.saveFailed }
        let root = URL(fileURLWithPath: String(cString: path), isDirectory: true)
        var outcome: Failure?
        do {
            let store = OfflineSessionStore(root: root)
            try store.initialize()
            try await run(store: store)
        } catch let failure as Failure {
            outcome = failure
        } catch OfflineSessionStore.Failure.commitUnknown {
            outcome = .commitUnknown
        } catch OfflineSessionStore.Failure.io {
            outcome = .saveFailed
        } catch {
            outcome = .failed
        }
        do { try FileManager.default.removeItem(at: root) } catch { throw Failure.commitUnknown }
        if let outcome { throw outcome }
    }
}
