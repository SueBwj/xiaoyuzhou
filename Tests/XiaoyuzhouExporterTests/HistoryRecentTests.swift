import Foundation
import Testing
@testable import XYZAXICore

@Suite("XIAO-24 local history recent")
struct HistoryRecentTests {
    @Test func firstRowAndSavedProgress() throws {
        try HistoryTests().withFile(HistoryTests().snapshot()) { file in
            let result = CLI.run(["history", "recent", "--input", file.path, "--format", "json"])
            let output = try #require(JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any])
            let rows = try #require(output["rows"] as? [[String: Any]])
            #expect(result.exitCode == 0)
            #expect(output["source"] as? String == "local_export")
            #expect(output["local_history_count"] as? Int == 4)
            #expect(output["truncated"] as? Bool == true)
            #expect(rows.count == 1)
            #expect(rows[0]["eid"] as? String == "ep-a")
            #expect(rows[0]["progress_seconds"] as? Int == 0)
            #expect(rows[0]["progress_status"] as? String == "present")
            let toon = CLI.run(["history", "recent", "--input", file.path])
            #expect(toon.output.contains("ep-a,First episode,A show,0,present"))
        }
    }

    @Test func missingFirstIDNeverSkipsOrInventsProgress() throws {
        let original = String(decoding: HistoryTests().snapshot("request_failed", "unknown"), as: UTF8.self)
        let missing = original.replacingOccurrences(of: "{\"eid\":\"ep-a\",\"title\":\"First episode\"", with: "{\"title\":\"First episode\"")
        try HistoryTests().withFile(Data(missing.utf8)) { file in
            let result = CLI.run(["history", "recent", "--input", file.path, "--format", "json"])
            let output = try #require(JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any])
            let rows = try #require(output["rows"] as? [[String: Any]])
            #expect(result.exitCode == 1)
            #expect(output["history_coverage"] as? String == "partial")
            #expect(rows.count == 1)
            #expect(rows[0]["title"] as? String == "First episode")
            #expect(rows[0]["eid"] is NSNull)
            #expect(rows[0]["progress_seconds"] is NSNull)
            #expect(rows[0]["progress_status"] as? String == "unknown")
        }
    }

    @Test func progressRequiresExactEpisodeID() throws {
        let original = String(decoding: HistoryTests().snapshot(), as: UTF8.self)
        let spaced = original.replacingOccurrences(of: "{\"eid\":\"ep-a\",\"title\":\"First episode\"", with: "{\"eid\":\" ep-a \",\"title\":\"First episode\"")
        try HistoryTests().withFile(Data(spaced.utf8)) { file in
            let result = CLI.run(["history", "recent", "--input", file.path, "--format", "json"])
            let output = try #require(JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any])
            let rows = try #require(output["rows"] as? [[String: Any]])
            #expect(result.exitCode == 0)
            #expect(rows[0]["eid"] as? String == " ep-a ")
            #expect(rows[0]["progress_seconds"] is NSNull)
            #expect(rows[0]["progress_status"] as? String == "unknown")
        }
    }

    @Test func emptyAndInputValidation() throws {
        let empty = Data("""
        {"schemaVersion":"1.0.0","exportedAt":"2026-01-02T00:00:00Z","metadata":{"sources":{"playHistory":{"pagesSucceeded":1,"rowCount":0,"hasMore":false,"hasMoreState":"exhausted","stopReason":"exhausted"}}},"records":{"playHistory":[],"episodeProgress":[]}}
        """.utf8)
        try HistoryTests().withFile(empty) { file in
            let result = CLI.run(["history", "recent", "--input", file.path, "--format", "json"])
            let output = try #require(JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any])
            #expect(result.exitCode == 0)
            #expect((output["rows"] as? [Any])?.isEmpty == true)
            #expect(CLI.run(["history", "recent", "--input", file.path, "--limit", "2"]).exitCode == 2)
        }
        #expect(CLI.run(["history", "recent"]).exitCode == 2)
        #expect(CLI.run(["history", "recent", "--input", "https://example.test/export.json"]).exitCode == 2)
        #expect(CLI.run(["history", "recent", "--help"]).output.contains("recent"))
    }
}
