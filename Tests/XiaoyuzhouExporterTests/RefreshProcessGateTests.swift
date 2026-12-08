import Foundation
import Testing

struct RefreshProcessGateTests {
    @Test("XIAO-24: injected refresh coordinates generations and fails safely across processes")
    func refreshProcessRegression() throws {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("refresh-process-gate-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [repository.appendingPathComponent("Tests/ProcessFixtures/run-refresh-probe.sh").path]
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
        #expect(process.terminationStatus == 0, "Refresh process regression failed: \(String(decoding: transcript, as: UTF8.self))")
    }
}
