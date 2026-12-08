import Foundation
import Testing
@testable import XYZAXICore

@Suite("XIAO-24 offline recommendations")
struct RecommendationsTests {
    private func data(_ json: String) -> Data { Data(json.utf8) }

    @Test func completeChartsRespectCategoryAndOrder() throws {
        for (kind, category) in [(Recommendations.Kind.hot, "HOT_EPISODES_IN_24_HOURS"), (.trending, "SKYROCKET_EPISODES"), (.new, "NEW_STAR_EPISODES")] {
            let page = data("""
            {"data":{"category":"\(category)","targetType":"EPISODE","items":[{"item":{"eid":"e2","title":"Second"}},{"item":{"eid":"e1","title":"First"}}]},"loadMoreKey":"ignored"}
            """)
            let result = try Recommendations.evaluate(kind, pages: [page])
            #expect(result.episodes.map(\.eid) == ["e2", "e1"])
            #expect(result.stop == .complete)
            #expect(result.pages == 1)
            #expect(throws: Recommendations.Failure.self) { try Recommendations.evaluate(.editor, pages: [page]) }
            #expect(throws: Recommendations.Failure.self) { try Recommendations.evaluate(.hot, pages: [data("{\"data\":{\"category\":\"WRONG\",\"targetType\":\"EPISODE\",\"items\":[]}}")]) }
        }
    }

    @Test func editorAndDiscoveryPreserveOrderAcrossEmptyPages() throws {
        let editor = [data("""
        {"data":[{"picks":[{"episode":{"eid":"a","title":"A"}},{"episode":{"eid":"b","title":"B"}}]}],"loadMoreKey":{"page":2}}
        """), data("""
        {"data":[{"picks":[{"episode":{"eid":"c","title":"C"}}]}]}
        """)]
        let result = try Recommendations.evaluate(.editor, pages: editor)
        #expect(result.episodes.map(\.eid) == ["a", "b", "c"])
        #expect(result.stop == .complete)
        let discovery = [data("""
        {"data":[{"type":"BANNER","data":{}}],"loadMoreKey":"next"}
        """), data("""
        {"data":[{"type":"PRESET_CONTENT","data":{"contents":[{"episode":{"eid":"p","title":"Preset"}}]}},{"type":"DISCOVERY_COLLECTION","data":[{"targetType":"PODCAST","target":{"eid":"skip","title":"Skip"}},{"targetType":"EPISODE","target":{"eid":"c","title":"Collection"}}]},{"type":"DISCOVERY_PICK","data":{"episode":{"eid":"d","title":"Pick"}}}]}
        """)]
        let found = try Recommendations.evaluate(.forYou, pages: discovery)
        #expect(found.episodes.map(\.eid) == ["p", "c", "d"])
        #expect(found.pages == 2)
        #expect(found.stop == .complete)
        let partial = try Recommendations.evaluate(.forYou, pages: [discovery[0]])
        #expect(partial.episodes.isEmpty)
        #expect(partial.stop == .unavailable)
    }

    @Test func cursorLoopAndBudgetDoNotClaimCompletion() throws {
        let a = data("{\"data\":[],\"loadMoreKey\":{\"page\":1}}")
        let b = data("{\"data\":[],\"loadMoreKey\":{\"page\":2}}")
        let loop = try Recommendations.evaluate(.forYou, pages: [a, b, a])
        #expect(loop.stop == .cursorLoop)
        #expect(loop.pages == 3)
        let pages = (1...9).map { data("{\"data\":[],\"loadMoreKey\":\($0)}") }
        let limited = try Recommendations.evaluate(.forYou, pages: pages, budget: 20)
        #expect(limited.stop == .budget)
        #expect(limited.pages == 8)
        let zero = try Recommendations.evaluate(.editor, pages: pages, budget: 0)
        #expect(zero.stop == .budget)
        #expect(zero.pages == 0)
    }
}
