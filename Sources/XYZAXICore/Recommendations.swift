import Foundation

enum Recommendations {
    enum Kind: String, Decodable {
        case hot, trending, new, editor, forYou = "for-you"

        var category: String? {
            switch self {
            case .hot: "HOT_EPISODES_IN_24_HOURS"
            case .trending: "SKYROCKET_EPISODES"
            case .new: "NEW_STAR_EPISODES"
            case .editor, .forYou: nil
            }
        }
    }

    struct Episode: Decodable, Equatable {
        let eid: String
        let title: String
    }
    enum Failure: Error { case invalidResponse, categoryMismatch }
    enum Stop: Equatable { case complete, cursorLoop, budget, unavailable }
    struct Result {
        let episodes: [Episode]
        let stop: Stop
        let pages: Int
    }

    private struct Envelope: Decodable {
        let data: JSON
        let loadMoreKey: JSON?
    }
    private enum JSON: Decodable, Equatable {
        case object([String: JSON]), array([JSON]), string(String), number(Double), bool(Bool), null
        init(from decoder: Decoder) throws {
            let c = try decoder.singleValueContainer()
            if c.decodeNil() { self = .null }
            else if let v = try? c.decode(Bool.self) { self = .bool(v) }
            else if let v = try? c.decode(String.self) { self = .string(v) }
            else if let v = try? c.decode(Double.self) { self = .number(v) }
            else if let v = try? c.decode([JSON].self) { self = .array(v) }
            else { self = .object(try c.decode([String: JSON].self)) }
        }
        subscript(_ key: String) -> JSON? {
            guard case .object(let value) = self else { return nil }
            return value[key]
        }
        var array: [JSON]? { if case .array(let a) = self { a } else { nil } }
        var string: String? { if case .string(let s) = self { s } else { nil } }
        var episode: Episode? {
            guard let id = self["eid"]?.string, !id.isEmpty,
                  let title = self["title"]?.string else { return nil }
            return Episode(eid: id, title: title)
        }
    }

    static func evaluate(_ kind: Kind, pages: [Data], budget: Int = 8) throws -> Result {
        guard budget > 0 else { return Result(episodes: [], stop: .budget, pages: 0) }
        let pageBudget = min(budget, 8)
        var episodes: [Episode] = []
        var seen: [JSON] = []
        for (index, bytes) in pages.prefix(pageBudget).enumerated() {
            let page: Envelope
            do { page = try JSONDecoder().decode(Envelope.self, from: bytes) }
            catch { throw Failure.invalidResponse }
            if let category = kind.category {
                guard page.data["category"]?.string == category,
                      page.data["targetType"]?.string == "EPISODE" else { throw Failure.categoryMismatch }
                guard let items = page.data["items"]?.array else { throw Failure.invalidResponse }
                episodes += items.compactMap { $0["item"]?.episode }
                return Result(episodes: episodes, stop: .complete, pages: 1)
            }
            guard let entries = page.data.array else { throw Failure.invalidResponse }
            switch kind {
            case .editor:
                for entry in entries {
                    guard let picks = entry["picks"]?.array else { throw Failure.invalidResponse }
                    episodes += picks.compactMap { $0["episode"]?.episode }
                }
            case .forYou:
                for module in entries {
                    switch module["type"]?.string {
                    case "PRESET_CONTENT":
                        episodes += (module["data"]?["contents"]?.array ?? []).compactMap { $0["episode"]?.episode }
                    case "DISCOVERY_COLLECTION":
                        episodes += (module["data"]?.array ?? []).compactMap {
                            $0["targetType"]?.string == "EPISODE" ? $0["target"]?.episode : nil
                        }
                    case "DISCOVERY_PICK":
                        if let episode = module["data"]?["episode"]?.episode { episodes.append(episode) }
                    default: break
                    }
                }
            default: break
            }
            guard let cursor = page.loadMoreKey, cursor != .null else {
                return Result(episodes: episodes, stop: .complete, pages: index + 1)
            }
            if seen.contains(cursor) { return Result(episodes: episodes, stop: .cursorLoop, pages: index + 1) }
            seen.append(cursor)
            if index + 1 == pageBudget { return Result(episodes: episodes, stop: .budget, pages: index + 1) }
        }
        return Result(episodes: episodes, stop: .unavailable, pages: min(pages.count, pageBudget))
    }
}
