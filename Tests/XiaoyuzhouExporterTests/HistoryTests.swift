import Darwin
import Foundation
import Testing
@testable import XYZAXICore
@testable import XiaoyuzhouExporterCore

private struct OfflineHistoryTransport: HTTPTransport {
    func send(operation: AllowedOperation, headers: [String: String], body: Data?) async throws -> HTTPResponseData {
        let response: String
        switch operation {
        case .playHistory:
            response = #"{"data":[{"episode":{"eid":"ep-a","pid":"show-a","title":"First episode","podcast":{"pid":"show-a","title":"A show"}}},{"episode":{"eid":"ep-a","pid":"show-a","title":"First episode","podcast":{"pid":"show-a","title":"A show"}}}]}"#
        case .episodeProgress:
            response = #"{"data":[{"eid":"ep-a","pid":"show-a","progress":0}]}"#
        case .subscriptions, .favoriteEpisodes, .favoriteComments:
            response = #"{"data":[]}"#
        default:
            throw URLError(.notConnectedToInternet)
        }
        return HTTPResponseData(statusCode: 200, headers: [:], body: Data(response.utf8))
    }
}

@Suite("XIAO-24 local history list")
struct HistoryTests {
    func snapshot(_ coverage: String = "exhausted", _ state: String = "exhausted") -> Data {
        Data("""
        {"schemaVersion":"1.0.0","exportedAt":"2026-01-02T00:00:00Z",
         "metadata":{"sources":{"playHistory":{"pagesSucceeded":1,"rowCount":4,"hasMore":\(state == "exhausted" ? "false" : "null"),"hasMoreState":"\(state)","stopReason":"\(coverage)"}}},
         "records":{"playHistory":[{"eid":"ep-a","title":"First episode","podcastTitle":"A show"},{"eid":"ep-b","title":"Second episode"},{"eid":"ep-a","title":"First episode"},{"eid":"ep-c","title":"Third episode"}],
         "episodeProgress":[{"eid":"ep-a","recordStatus":"returned","progressSeconds":0,"fieldStates":{"progressSeconds":"present"}},{"eid":"ep-b","recordStatus":"not_returned"}]}}
        """.utf8)
    }
    func withFile(_ data: Data, _ body: (URL) throws -> Void) throws {
        let resolved = try #require(realpath(FileManager.default.temporaryDirectory.path, nil))
        defer { free(resolved) }
        let directory = URL(fileURLWithPath: String(cString: resolved), isDirectory: true).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("export.json")
        try data.write(to: file)
        try body(file)
    }
    @Test func generatedExportIsReadable() async throws {
        let resolved = try #require(realpath(FileManager.default.temporaryDirectory.path, nil))
        defer { free(resolved) }
        let directory = URL(fileURLWithPath: String(cString: resolved), isDirectory: true).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("export.json")
        let store = KeychainCredentialStore(operations: FakeSecItemClient())
        try store.save(StoredCredentials(accessToken: "fixture-access", refreshToken: "fixture-refresh", deviceId: "fixture-device", savedAt: "2026-01-02T00:00:00Z"))
        let exporter = ExporterCLI(io: FakeTerminalIO(), transport: OfflineHistoryTransport(), credentialStore: store)
        let exported = await exporter.run(arguments: ["xyz-export", "export", "--output", file.path])
        #expect(exported == 0)
        let result = CLI.run(["history", "list", "--input", file.path, "--format", "json"])
        #expect(result.exitCode == 0)
        let object = try #require(JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any])
        let rows = try #require(object["rows"] as? [[String: Any]])
        #expect(rows.count == 2)
        #expect(rows.compactMap { $0["eid"] as? String } == ["ep-a", "ep-a"])
        #expect(rows[0]["progress_seconds"] as? Int == 0)
    }
    @Test func orderProgressCoverageAndTruncation() throws {
        try withFile(snapshot()) { file in
            let result = CLI.run(["history", "list", "--input", file.path, "--limit", "2", "--format", "json"])
            #expect(result.exitCode == 0)
            let object = try #require(JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any])
            #expect(object["history_coverage"] as? String == "complete")
            #expect(object["local_history_count"] as? Int == 4)
            #expect(object["truncated"] as? Bool == true)
            let rows = try #require(object["rows"] as? [[String: Any]])
            #expect(rows.compactMap { $0["eid"] as? String } == ["ep-a", "ep-b"])
            #expect(rows[0]["progress_seconds"] as? Int == 0)
            #expect(rows[1]["progress_seconds"] is NSNull)
            #expect(rows[1]["progress_status"] as? String == "not_returned")
            let all = CLI.run(["history", "list", "--input", file.path, "--fields", "eid", "--format", "json"])
            let allObject = try #require(JSONSerialization.jsonObject(with: Data(all.output.utf8)) as? [String: Any])
            let allRows = try #require(allObject["rows"] as? [[String: Any]])
            #expect(allRows.compactMap { $0["eid"] as? String } == ["ep-a", "ep-b", "ep-a", "ep-c"])
            #expect(allRows.allSatisfy { $0.count == 1 })
            let toon = CLI.run(["history", "list", "--input", file.path, "--fields", "eid"])
            #expect(toon.exitCode == 0)
            #expect(toon.output.contains("rows[4]{eid}:\n  ep-a\n  ep-b\n  ep-a\n  ep-c\n"))
        }
    }
    @Test func trimmedIDAndExactIntegerProgress() throws {
        let data = Data("""
        {"schemaVersion":"1.0.0","exportedAt":"2026-01-02T00:00:00Z","metadata":{"sources":{"playHistory":{"pagesSucceeded":1,"rowCount":1,"hasMore":false,"hasMoreState":"exhausted","stopReason":"exhausted"}}},"records":{"playHistory":[{"eid":"  ep-a  "}],"episodeProgress":[{"eid":"ep-a","recordStatus":"returned","progressSeconds":9007199254740993,"fieldStates":{"progressSeconds":"present"}}]}}
        """.utf8)
        try withFile(data) { file in
            let snapshot = try HistorySnapshot.load(path: file.path)
            guard case .matched(let progress) = snapshot.progress(forEpisodeID: "  ep-a  ") else { Issue.record("Expected matching saved progress"); return }
            #expect(progress.progressSeconds == 9_007_199_254_740_993)
            for format in ["toon", "json"] {
                let result = CLI.run(["history", "list", "--input", file.path, "--format", format])
                #expect(result.exitCode == 0)
                #expect(result.output.contains("9007199254740993"))
                #expect(result.output.contains("  ep-a  "))
            }
        }
    }
    @Test func duplicateProgressIsAmbiguous() throws {
        let input = String(decoding: snapshot(), as: UTF8.self)
        let duplicate = input.replacingOccurrences(of: "\"episodeProgress\":[", with: "\"episodeProgress\":[{\"eid\":\"ep-a\",\"recordStatus\":\"not_returned\"},")
        try withFile(Data(duplicate.utf8)) { file in
            let result = CLI.run(["history", "list", "--input", file.path, "--format", "json"])
            let object = try #require(JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any])
            let rows = try #require(object["rows"] as? [[String: Any]])
            #expect(rows[0]["progress_status"] as? String == "ambiguous")
            #expect(rows[0]["progress_seconds"] is NSNull)
            #expect(rows[1]["progress_status"] as? String == "not_returned")
        }
    }
    @Test func limitsApplyToValidHistory() throws {
        let rows = (0..<101).map { ["eid": "episode-\($0)"] }
        let object: [String: Any] = ["schemaVersion": "1.0.0", "exportedAt": "2026-01-02T00:00:00Z", "metadata": ["sources": ["playHistory": ["pagesSucceeded": 1, "rowCount": 101, "hasMore": false, "hasMoreState": "exhausted", "stopReason": "exhausted"]]], "records": ["playHistory": rows, "episodeProgress": []]]
        try withFile(JSONSerialization.data(withJSONObject: object)) { file in
            for (options, expected) in [([String](), 20), (["--limit", "100"], 100)] {
                let result = CLI.run(["history", "list", "--input", file.path, "--format", "json"] + options)
                let output = try #require(JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any])
                #expect(result.exitCode == 0)
                #expect((output["rows"] as? [Any])?.count == expected)
                #expect(output["truncated"] as? Bool == true)
            }
        }
    }
    @Test func missingAndContradictoryCoverageRemainUnknown() throws {
        let input = String(decoding: snapshot(), as: UTF8.self)
        for text in [input.replacingOccurrences(of: "\"rowCount\":4,", with: ""), input.replacingOccurrences(of: "\"hasMore\":false", with: "\"hasMore\":true"), input.replacingOccurrences(of: "\"stopReason\":\"exhausted\"", with: "\"stopReason\":\"exhausted\",\"error\":{}") ] {
            try withFile(Data(text.utf8)) { file in
                let result = CLI.run(["history", "list", "--input", file.path, "--format", "json"])
                let output = try #require(JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any])
                #expect(result.exitCode == 1)
                #expect(output["history_coverage"] as? String == "unknown")
                #expect((output["rows"] as? [Any])?.count == 4)
            }
        }
    }
    @Test func missingNullAndFailedProgressRemainDistinct() throws {
        let data = Data("""
        {"schemaVersion":"1.0.0","exportedAt":"2026-01-02T00:00:00Z","metadata":{"sources":{"playHistory":{"pagesSucceeded":1,"rowCount":3,"hasMore":false,"hasMoreState":"exhausted","stopReason":"exhausted"}}},"records":{"playHistory":[{"eid":"a"},{"eid":"b"},{"eid":"c"}],"episodeProgress":[{"eid":"a","recordStatus":"returned","fieldStates":{"progressSeconds":"missing"}},{"eid":"b","recordStatus":"returned","progressSeconds":null,"fieldStates":{"progressSeconds":"explicit_null"}},{"eid":"c","recordStatus":"unverified_request_failed"}]}}
        """.utf8)
        try withFile(data) { file in
            let result = CLI.run(["history", "list", "--input", file.path, "--format", "json"])
            let object = try #require(JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any])
            let rows = try #require(object["rows"] as? [[String: Any]])
            #expect(result.exitCode == 0)
            #expect(rows.compactMap { $0["progress_status"] as? String } == ["missing", "explicit_null", "unverified_request_failed"])
            #expect(rows.allSatisfy { $0["progress_seconds"] is NSNull })
        }
    }
    @Test func completeEmptyAndUnknownCoverage() throws {
        let empty = Data("""
        {"schemaVersion":"1.0.0","exportedAt":"2026-01-02T00:00:00Z","metadata":{"sources":{"playHistory":{"pagesSucceeded":1,"rowCount":0,"hasMore":false,"hasMoreState":"exhausted","stopReason":"exhausted"}}},"records":{"playHistory":[],"episodeProgress":[]}}
        """.utf8)
        try withFile(empty) { file in
            let result = CLI.run(["history", "list", "--input", file.path, "--format", "json"])
            #expect(result.exitCode == 0)
            let object = try #require(JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any])
            #expect(object["history_coverage"] as? String == "complete")
            #expect((object["rows"] as? [Any])?.isEmpty == true)
        }
        try withFile(snapshot("not_requested", "unknown")) { file in
            let result = CLI.run(["history", "list", "--input", file.path, "--format", "json"])
            #expect(result.exitCode == 1)
            #expect(result.output.contains("unknown"))
            #expect(result.output.contains("First episode"))
        }
    }
    @Test func partialAndInvalidInputs() throws {
        try withFile(snapshot("request_failed", "unknown")) { file in
            let result = CLI.run(["history", "list", "--input", file.path, "--format", "json"])
            #expect(result.exitCode == 1)
            #expect(result.output.contains("partial"))
            #expect(result.output.contains("First episode"))
            let link = file.deletingLastPathComponent().appendingPathComponent("link")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
            #expect(CLI.run(["history", "list", "--input", link.path]).exitCode == 1)
            let parentLink = file.deletingLastPathComponent().appendingPathComponent("parent-link")
            try FileManager.default.createSymbolicLink(at: parentLink, withDestinationURL: file.deletingLastPathComponent())
            #expect(CLI.run(["history", "list", "--input", parentLink.appendingPathComponent("export.json").path]).exitCode == 1)
            #expect(CLI.run(["history", "list", "--input", file.deletingLastPathComponent().path]).exitCode == 1)
            #expect(CLI.run(["history", "list", "--input", file.path + "/"]).exitCode == 1)
            #expect(CLI.run(["history", "list", "--input", file.path, "--limit", "101"]).exitCode == 2)
            #expect(CLI.run(["history", "list"]).exitCode == 2)
        }
        try withFile(snapshot() + Data(repeating: 32, count: 10 * 1024 * 1024)) { file in
            #expect(CLI.run(["history", "list", "--input", file.path]).exitCode == 1)
        }
        try withFile(Data("secret invalid JSON".utf8)) { file in
            let result = CLI.run(["history", "list", "--input", file.path])
            #expect(result.exitCode == 1)
            #expect(!result.output.contains("secret"))
        }
        #expect(CLI.run(["history", "list", "--input", "https://example.test/a"]).exitCode == 2)
        try withFile(Data(String(decoding: snapshot(), as: UTF8.self).replacingOccurrences(of: "1.0.0", with: "2.0.0").utf8)) { file in
            #expect(CLI.run(["history", "list", "--input", file.path]).exitCode == 1)
        }
    }
}
