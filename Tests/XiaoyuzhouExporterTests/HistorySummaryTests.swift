import Darwin
import Foundation
import Testing
@testable import XYZAXICore

@Suite("XIAO-24 local history summary")
struct HistorySummaryTests {
    @Test func countsAndCoverage() throws {
        let resolved = try #require(realpath(FileManager.default.temporaryDirectory.path, nil))
        defer { free(resolved) }
        let file = URL(fileURLWithPath: String(cString: resolved), isDirectory: true).appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let text = """
        {"schemaVersion":"1.0.0","exportedAt":"2026-01-02T00:00:00Z","metadata":{"sources":{"playHistory":{"pagesSucceeded":1,"rowCount":4,"hasMore":false,"hasMoreState":"exhausted","stopReason":"exhausted"}}},"records":{"playHistory":[{"eid":"ep-a","pid":"show-a"},{"eid":"ep-a","pid":"show-a"},{"eid":"ep-b","pid":"show-a"},{"eid":" ","title":"Unknown"}],"episodeProgress":[]}}
        """
        try Data(text.utf8).write(to: file)
        let result = CLI.run(["history", "summary", "--input", file.path, "--format", "json"])
        let object = try #require(JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any])
        #expect(result.exitCode == 0)
        #expect(object["local_history_count"] as? Int == 4)
        #expect(object["distinct_episode_count"] as? Int == 2)
        #expect(object["missing_episode_id_count"] as? Int == 1)
        #expect(object["duplicate_episode_id_count"] as? Int == 1)
        #expect(object["distinct_podcast_count"] as? Int == 1)
        #expect(object["missing_podcast_id_count"] as? Int == 1)
        #expect(object["duplicate_podcast_id_count"] as? Int == 2)
        #expect(object["history_coverage"] as? String == "complete")
        let toon = CLI.run(["history", "summary", "--input", file.path])
        #expect(toon.output.contains("distinct_episode_count: 2"))
        try Data(text.replacingOccurrences(of: "\"rowCount\":4", with: "\"rowCount\":3").utf8).write(to: file)
        let unknown = CLI.run(["history", "summary", "--input", file.path])
        #expect(unknown.exitCode == 1)
        #expect(unknown.output.contains("history_coverage: unknown"))
        let partialText = text.replacingOccurrences(of: "\"hasMore\":false,\"hasMoreState\":\"exhausted\",\"stopReason\":\"exhausted\"", with: "\"hasMore\":true,\"hasMoreState\":\"more_available\",\"stopReason\":\"max_pages_reached\"")
        try Data(partialText.utf8).write(to: file)
        let partial = CLI.run(["history", "summary", "--input", file.path])
        #expect(partial.exitCode == 1)
        #expect(partial.output.contains("history_coverage: partial"))
        #expect(partial.output.contains("local_history_count: 4"))
        #expect(CLI.run(["history", "summary", "--input", "https://example.test/export"]).exitCode == 2)
        #expect(CLI.run(["history", "summary"]).exitCode == 2)
    }
}
