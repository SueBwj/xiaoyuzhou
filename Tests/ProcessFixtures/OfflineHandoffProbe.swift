import Darwin
import Foundation
@_spi(OfflineSessionTesting) import XiaoyuzhouExporterCore
@_spi(OfflineSessionTesting) import XYZAXICore

private func emit(_ text: String) {
    FileHandle.standardOutput.write(Data((text + "\n").utf8))
}

private actor Wire: HTTPTransport {
    let mode: String
    var refreshed = false
    init(_ mode: String) { self.mode = mode }
    func send(operation: AllowedOperation, headers: [String: String], body: Data?) async throws -> HTTPResponseData {
        if operation == .refreshToken {
            emit("refresh")
            if mode == "crash" { _exit(23) }
            if mode == "hold" {
                emit("claimed")
                guard readLine() == "continue" else { throw OfflineSessionStore.Failure.io }
            }
            refreshed = true
            return HTTPResponseData(statusCode: 200, headers: ["x-jike-access-token": "synthetic-renewed-access", "x-jike-refresh-token": "synthetic-renewed-refresh"], body: Data())
        }
        emit("read")
        let status = mode == "forbidden" ? 403 : (refreshed ? 200 : 401)
        let body = mode == "challenge" ? "{\"type\":\"challenge\"}" : "{}"
        return HTTPResponseData(statusCode: status, headers: [:], body: Data(body.utf8))
    }
}

@main struct OfflineHandoffProbe {
    static func main() async throws {
        let arguments = CommandLine.arguments
        let fault: OfflineSessionStore.SaveFault = arguments[1] == "savefail" ? .before : (arguments[1] == "saveunknown" ? .after : .none)
        let store = OfflineSessionStore(root: URL(fileURLWithPath: arguments[2], isDirectory: true), saveFault: fault)
        switch arguments[1] {
        case "login":
            try store.initialize()
            let result = await CLI.runAsync(["auth", "login", "--offline"], offlineLogin: { try await OfflineLogin.run(store: store) })
            guard result.exitCode == 0 else { emit("failed"); return }
            emit("login")
        case "relogin":
            try await OfflineLogin.run(store: store)
            emit("login")
        case "logout":
            try store.clear()
            emit("logout")
        default:
            let snapshot = try store.sessionSnapshot()
            guard var credentials = snapshot.credentials else { emit("empty \(snapshot.generation)"); return }
            let client = XiaoyuzhouClient(transport: Wire(arguments[1]), credentialStore: store, refreshClaimStore: store, refreshGeneration: snapshot.generation)
            do {
                _ = try await client.performRead(operation: .subscriptions, payload: [:], credentials: &credentials)
                emit("success")
            } catch { emit("failure") }
            let final = try store.sessionSnapshot()
            emit("generation \(final.generation)")
        }
    }
}
