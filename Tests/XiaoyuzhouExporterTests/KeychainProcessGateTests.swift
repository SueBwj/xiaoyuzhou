import Foundation
import Testing

struct KeychainProcessGateTests {
    @Test("XIAO-57: KeychainSessionCoordinator coordinates QR login, 401 single refresh, crash claim, and logout across processes")
    func keychainProcessRegression() throws {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("keychain-process-gate-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [repository.appendingPathComponent("Tests/ProcessFixtures/run-keychain-handoff.sh").path]
        process.currentDirectoryURL = repository
        var environment = ProcessInfo.processInfo.environment
        environment["TASK_TEMP"] = scratch.path
        process.environment = environment
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let transcript = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        #expect(process.terminationReason == .exit)
        #expect(process.terminationStatus == 0, "Keychain process regression failed: \(String(decoding: transcript, as: UTF8.self))")
    }
}
