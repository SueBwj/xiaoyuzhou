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
        #expect(preview["description_characters"] as? Int == text.count)
        #expect(preview["shownotes_characters"] as? Int == text.count)
        #expect(preview["description_truncated"] as? Bool == true)
        #expect(preview["shownotes_truncated"] as? Bool == true)
        #expect(preview["truncated"] as? Bool == true)
        let help = try #require(preview["help"] as? [String])
        #expect(help.contains { $0.contains("xyz-axi episode view episode-1 --full") })
        let full = try rendered(data, full: true)
        #expect(full["description"] as? String == text)
        #expect(full["shownotes"] as? String == text)
        #expect(full["shownotes_truncated"] as? Bool == false)
        #expect(full["truncated"] as? Bool == false)
        #expect(full["help"] == nil)
    }

    @Test func missingFieldsRemainUnknownAndEmptyTextRemainsEmpty() throws {
        let object = try rendered(response(["eid": "episode-1", "description": ""]))
        #expect(object["title"] is NSNull)
        #expect(object["shownotes"] is NSNull)
        #expect(object["shownotes_characters"] is NSNull)
        #expect(object["description"] as? String == "")
        #expect(object["description_characters"] as? Int == 0)
        #expect(object["description_truncated"] as? Bool == false)
        #expect(object["has_transcript_media_id"] as? Bool == false)
    }

    @Test func sanitizesControlSequencesAndHTMLWhileResolvingTranscriptMediaID() throws {
        let raw = try response([
            "eid": "episode-1",
            "title": "\u{1B}[31m标题\u{1B}[0m\u{0007}",
            "description": "简介&#x1b;[2J&#X1B;[31m &amp; 笔记",
            "shownotes": "<p><strong>重点</strong></p><script>alert(1)</script><ul><li>第一条</li><li><a href=\"https://example.invalid/ref\">参考链接</a></li><li><a href=\"javascript:alert(2)\">忽略脚本</a></li></ul>",
            "duration": 3600,
            "pubDate": "2026-12-01T08:00:00.000Z",
            "podcast": ["pid": "pod-1", "title": "播客\u{001B}]0;evil\u{0007}名称"],
            "transcript": ["mediaId": "nested-media-1"],
            "media": ["id": "fallback-media-1"],
        ])
        let obj = try rendered(raw, full: true)
        #expect(obj["title"] as? String == "标题")
        #expect(obj["podcast_title"] as? String == "播客名称")
        #expect(obj["pid"] as? String == "pod-1")
        #expect(obj["duration_seconds"] as? Int == 3600)
        #expect(obj["description"] as? String == "简介 & 笔记")
        #expect(obj["shownotes"] as? String == "重点\n- 第一条\n- 参考链接 (https://example.invalid/ref)\n- 忽略脚本")
        #expect(obj["has_transcript_media_id"] as? Bool == true)

        let parsed = try EpisodeDetail.parse(requestedID: "episode-1", response: raw)
        #expect(parsed.transcriptMediaID == "nested-media-1")
        #expect(parsed.transcriptMediaIDSource == "transcript.mediaId")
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
