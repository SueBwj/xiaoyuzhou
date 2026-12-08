import Foundation
import Testing
@testable import XYZAXICore

@Suite("XIAO-17 local transcript commands")
struct TranscriptTests {
    // Public-domain words from John F. Kennedy's 1961 inaugural address; timestamps exercise the local format.
    private let transcript = """
    [{"startMs":5200,"text":"ask what you can do for your country."},
     {"startMs":0,"text":"And so, my fellow Americans:"},
     {"startMs":5200,"text":"ask not what your country can do for you"}]
    """

    private func withInput(_ body: (URL, URL) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let input = directory.appendingPathComponent("transcript.json")
        try Data(transcript.utf8).write(to: input)
        try body(input, directory)
    }
    private func json(_ result: XYZAXICore.Result) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any])
    }
    @Test func sortedMergedAndWindowed() throws {
        try withInput { input, _ in
            let result = CLI.run(["transcript", "view", "--input", input.path, "--from", "5.2", "--to", "6", "--format", "json"])
            #expect(result.exitCode == 0)
            let object = try json(result)
            #expect(object["source"] as? String == "local_file")
            let segments = try #require(object["segments"] as? [[String: Any]])
            #expect(segments.count == 1)
            #expect(segments[0]["start_ms"] as? Int == 5200)
            #expect(segments[0]["text"] as? String == "ask what you can do for your country. ask not what your country can do for you")
            let empty = try json(CLI.run(["transcript", "view", "--input", input.path, "--to", "0", "--format", "json"]))
            #expect(empty["returned"] as? Int == 0)
        }
    }
    @Test func searchAndExportRefuseOverwrite() throws {
        try withInput { input, dir in
            let search = try json(CLI.run(["transcript", "search", "Americans", "--input", input.path, "--context", "1", "--format", "json"]))
            #expect(search["matches"] as? Int == 1)
            #expect(search["returned"] as? Int == 2)
            let noMatch = try json(CLI.run(["transcript", "search", "not present", "--input", input.path, "--format", "json"]))
            #expect(noMatch["returned"] as? Int == 0)
            let output = dir.appendingPathComponent("result.json")
            let args = ["transcript", "export", "--input", input.path, "--output", output.path, "--file-format", "json", "--format", "json"]
            #expect(CLI.run(args).exitCode == 0)
            let data = try Data(contentsOf: output)
            let exported = try #require(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
            #expect(exported.count == 2)
            #expect(exported[0]["text"] as? String == "And so, my fellow Americans:")
            let attributes = try FileManager.default.attributesOfItem(atPath: output.path)
            #expect((attributes[.posixPermissions] as? Int) == 0o600)
            #expect(CLI.run(args).exitCode == 1)
            #expect(try Data(contentsOf: output) == data)
        }
    }
    @Test func previewTruncationAndMarkdown() throws {
        try withInput { input, dir in
            let longText = String(repeating: "a", count: 1001)
            let data = try JSONSerialization.data(withJSONObject: [["startMs": 0, "text": longText]])
            try data.write(to: input)
            let preview = try json(CLI.run(["transcript", "view", "--input", input.path, "--format", "json"]))
            #expect(preview["truncated"] as? Bool == true)
            let segments = try #require(preview["segments"] as? [[String: Any]])
            #expect((segments[0]["text"] as? String)?.count == 1000)
            let full = try json(CLI.run(["transcript", "view", "--input", input.path, "--full", "--format", "json"]))
            #expect(full["truncated"] as? Bool == false)
            let output = dir.appendingPathComponent("result.md")
            #expect(CLI.run(["transcript", "export", "--input", input.path, "--output", output.path]).exitCode == 0)
            #expect(try String(contentsOf: output, encoding: .utf8) == "[0 ms] " + longText + "\n")
        }
    }
    @Test func validationAndMalformedInput() throws {
        try withInput { input, dir in
            #expect(CLI.run(["transcript", "view", "--input", input.path, "--from", "3", "--to", "2"]).exitCode == 2)
            #expect(CLI.run(["transcript", "view", "--help", "--unknown"]).exitCode == 2)
            let bad = dir.appendingPathComponent("bad.json")
            try Data("not json".utf8).write(to: bad)
            #expect(CLI.run(["transcript", "view", "--input", bad.path]).exitCode == 1)
            let oversized = dir.appendingPathComponent("large.json")
            var large = Data("[]".utf8)
            large.append(Data(repeating: 32, count: 10 * 1024 * 1024))
            try large.write(to: oversized)
            #expect(CLI.run(["transcript", "view", "--input", oversized.path]).exitCode == 1)
            let empty = dir.appendingPathComponent("empty.json")
            try Data("[]".utf8).write(to: empty)
            let result = try json(CLI.run(["transcript", "view", "--input", empty.path, "--format", "json"]))
            #expect(result["returned"] as? Int == 0)
        }
    }
}
