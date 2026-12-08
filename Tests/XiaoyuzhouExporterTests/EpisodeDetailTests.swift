import Foundation
import Testing
@testable import XYZAXICore

@Suite("XIAO-24 offline episode detail")
struct EpisodeDetailTests {
    private func response(_ fields: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["data": fields])
    }
    private func rendered(_ data: Data, id: String = "episode-1", full: Bool = false) throws -> [String: Any] {
        let value = try EpisodeDetail.render(requestedID: id, response: data, full: full)
        let json = Renderer.render(value, format: .json)
        return try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    }

    @Test func previewAndFullPreserveSuppliedText() throws {
        let text = String(repeating: "节目", count: 501) + " https://example.invalid/notes"
        let data = try response(["eid": "episode-1", "title": "离线单集", "description": text, "shownotes": text])
        let preview = try rendered(data)
        #expect(preview["eid"] as? String == "episode-1")
        #expect(preview["title"] as? String == "离线单集")
        #expect(preview["description"] as? String == String(text.prefix(1000)))
        #expect(preview["shownotes"] as? String == String(text.prefix(1000)))
        #expect(preview["description_truncated"] as? Bool == true)
        #expect(preview["shownotes_truncated"] as? Bool == true)
        let full = try rendered(data, full: true)
        #expect(full["description"] as? String == text)
        #expect(full["shownotes"] as? String == text)
        #expect(full["shownotes_truncated"] as? Bool == false)
    }

    @Test func missingFieldsRemainUnknownAndEmptyTextRemainsEmpty() throws {
        let object = try rendered(response(["eid": "episode-1", "description": ""]))
        #expect(object["title"] is NSNull)
        #expect(object["shownotes"] is NSNull)
        #expect(object["description"] as? String == "")
        #expect(object["description_truncated"] as? Bool == false)
    }

    @Test func rejectsInvalidOrMismatchedDetail() throws {
        #expect(throws: EpisodeDetail.Failure.invalidRequestID) { try EpisodeDetail.render(requestedID: " ", response: Data()) }
        #expect(throws: EpisodeDetail.Failure.invalidResponse) { try EpisodeDetail.render(requestedID: "episode-1", response: Data("not json".utf8)) }
        #expect(throws: EpisodeDetail.Failure.invalidResponse) { try EpisodeDetail.render(requestedID: "episode-1", response: Data("{\"eid\":\"episode-1\"}".utf8)) }
        #expect(throws: EpisodeDetail.Failure.missingID) { try EpisodeDetail.render(requestedID: "episode-1", response: response(["title": "missing"])) }
        #expect(throws: EpisodeDetail.Failure.mismatchedID) { try EpisodeDetail.render(requestedID: "episode-1", response: response(["eid": "episode-2"])) }
        #expect(throws: EpisodeDetail.Failure.invalidResponse) { try EpisodeDetail.render(requestedID: "episode-1", response: response(["eid": "episode-1", "title": 123])) }
    }
}
