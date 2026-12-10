import Foundation
import XiaoyuzhouExporterCore

enum Recommendations {
    enum Kind: String, Decodable, CaseIterable {
        case hot, trending, new, editor, forYou = "for-you"

        var category: String? {
            switch self {
            case .hot: "HOT_EPISODES_IN_24_HOURS"
            case .trending: "SKYROCKET_EPISODES"
            case .new: "NEW_STAR_EPISODES"
            case .editor, .forYou: nil
            }
        }

        var operation: XYZAXIOperation {
            switch self {
            case .hot, .trending, .new: return .topListGet
            case .editor: return .editorPickList
            case .forYou: return .discoveryFeedList
            }
        }

        var supportsPagination: Bool {
            category == nil
        }
    }

    struct Episode: Decodable, Equatable {
        let eid: String
        let title: String
        let pid: String?
        let podcastTitle: String?
        let pubDate: String?
        let durationSeconds: Int?
        let description: String?
        let descriptionTruncated: Bool

        init(
            eid: String,
            title: String,
            pid: String? = nil,
            podcastTitle: String? = nil,
            pubDate: String? = nil,
            durationSeconds: Int? = nil,
            description: String? = nil,
            descriptionTruncated: Bool = false
        ) {
            self.eid = eid
            self.title = title
            self.pid = pid
            self.podcastTitle = podcastTitle
            self.pubDate = pubDate
            self.durationSeconds = durationSeconds
            self.description = description
            self.descriptionTruncated = descriptionTruncated
        }

        var summary: AXIEpisodeSummary {
            AXIEpisodeSummary(
                eid: eid,
                pid: pid,
                title: title,
                podcastTitle: podcastTitle,
                pubDate: pubDate,
                durationSeconds: durationSeconds,
                description: description,
                descriptionTruncated: descriptionTruncated
            )
        }
    }

    enum Failure: Error { case invalidResponse, categoryMismatch }

    enum Stop: Equatable {
        case complete, cursorLoop, budget, unavailable

        var apiValue: String {
            switch self {
            case .complete: return "complete"
            case .cursorLoop: return "cursor_loop"
            case .budget: return "budget"
            case .unavailable: return "unavailable"
            }
        }
    }

    struct Result {
        let episodes: [Episode]
        let stop: Stop
        let pages: Int
        let nextCursor: JSONValue?

        init(episodes: [Episode], stop: Stop, pages: Int, nextCursor: JSONValue? = nil) {
            self.episodes = episodes
            self.stop = stop
            self.pages = pages
            self.nextCursor = nextCursor
        }
    }

    struct LiveResult {
        let result: Result
        let refreshed: Bool
    }

    private struct ParsedPage {
        let episodes: [Episode]
        let loadMoreKey: JSONValue?
        let isChart: Bool
    }

    private static func extractEpisode(from obj: [String: JSONValue]) -> Episode? {
        let parsed = AXIEpisodeFields.extractLenientEpisodeSummary(from: obj)
        guard let eid = parsed.eid, !eid.isEmpty,
              let title = parsed.title
        else {
            return nil
        }
        return Episode(
            eid: eid,
            title: title,
            pid: parsed.pid,
            podcastTitle: parsed.podcastTitle,
            pubDate: parsed.pubDate,
            durationSeconds: parsed.durationSeconds,
            description: parsed.description,
            descriptionTruncated: parsed.descriptionTruncated
        )
    }

    private static func extractWrappedOrDirectEpisode(from element: JSONValue) -> Episode? {
        guard let obj = element.objectValue else { return nil }
        if let wrapped = obj["episode"]?.objectValue {
            return extractEpisode(from: wrapped)
        }
        return extractEpisode(from: obj)
    }

    private static func parsePage(_ kind: Kind, json: JSONValue) throws -> ParsedPage {
        guard let root = json.objectValue, let data = root["data"] else {
            throw Failure.invalidResponse
        }
        let loadMoreKey = CursorCodec.normalizedCursor(root["loadMoreKey"])

        if let category = kind.category {
            guard let dataObj = data.objectValue,
                  dataObj["category"]?.stringValue == category,
                  dataObj["targetType"]?.stringValue == "EPISODE"
            else {
                throw Failure.categoryMismatch
            }
            guard let items = dataObj["items"]?.arrayValue else {
                throw Failure.invalidResponse
            }
            let episodes = items.compactMap { $0.objectValue?["item"]?.objectValue.flatMap(extractEpisode) }
            return ParsedPage(episodes: episodes, loadMoreKey: nil, isChart: true)
        }

        guard let entries = data.arrayValue else {
            throw Failure.invalidResponse
        }
        var episodes: [Episode] = []
        switch kind {
        case .editor:
            for entry in entries {
                guard let picks = entry.objectValue?["picks"]?.arrayValue else {
                    throw Failure.invalidResponse
                }
                episodes += picks.compactMap { $0.objectValue?["episode"]?.objectValue.flatMap(extractEpisode) }
            }
        case .forYou:
            for module in entries {
                guard let moduleObj = module.objectValue else { continue }
                switch moduleObj["type"]?.stringValue {
                case "PRESET_CONTENT":
                    let contents = moduleObj["data"]?.objectValue?["contents"]?.arrayValue ?? []
                    episodes += contents.compactMap { $0.objectValue?["episode"]?.objectValue.flatMap(extractEpisode) }
                case "DISCOVERY_COLLECTION":
                    let targets = moduleObj["data"]?.arrayValue ?? []
                    for item in targets {
                        guard let itemObj = item.objectValue,
                              itemObj["targetType"]?.stringValue == "EPISODE",
                              let target = itemObj["target"]
                        else {
                            continue
                        }
                        if let targetObj = target.objectValue {
                            if let ep = targetObj["episode"]?.objectValue.flatMap(extractEpisode) ?? extractEpisode(from: targetObj) {
                                episodes.append(ep)
                            }
                        } else if let targetArr = target.arrayValue {
                            episodes += targetArr.compactMap(extractWrappedOrDirectEpisode)
                        }
                    }
                case "DISCOVERY_PICK":
                    if let dataObj = moduleObj["data"]?.objectValue,
                       let epObj = dataObj["episode"]?.objectValue,
                       let ep = extractEpisode(from: epObj)
                    {
                        episodes.append(ep)
                    } else if let dataArr = moduleObj["data"]?.arrayValue {
                        episodes += dataArr.compactMap(extractWrappedOrDirectEpisode)
                    }
                default:
                    break
                }
            }
        case .hot, .trending, .new:
            break
        }
        return ParsedPage(episodes: episodes, loadMoreKey: loadMoreKey, isChart: false)
    }

    static func evaluate(_ kind: Kind, pages: [Data], budget: Int = 8) throws -> Result {
        guard budget > 0 else { return Result(episodes: [], stop: .budget, pages: 0) }
        let pageBudget = min(budget, 8)
        var episodes: [Episode] = []
        var seen: [JSONValue] = []
        for (index, bytes) in pages.prefix(pageBudget).enumerated() {
            let parsed: JSONValue
            do { parsed = try JSONValue.parse(data: bytes) }
            catch { throw Failure.invalidResponse }
            let page = try parsePage(kind, json: parsed)
            episodes += page.episodes
            if page.isChart {
                return Result(episodes: episodes, stop: .complete, pages: 1, nextCursor: nil)
            }
            guard let cursor = page.loadMoreKey else {
                return Result(episodes: episodes, stop: .complete, pages: index + 1, nextCursor: nil)
            }
            if seen.contains(cursor) {
                return Result(episodes: episodes, stop: .cursorLoop, pages: index + 1, nextCursor: nil)
            }
            seen.append(cursor)
            if index + 1 == pageBudget {
                return Result(episodes: episodes, stop: .budget, pages: index + 1, nextCursor: cursor)
            }
        }
        return Result(episodes: episodes, stop: .unavailable, pages: min(pages.count, pageBudget), nextCursor: nil)
    }

    static func fetchLive(
        kind: Kind,
        initialCursor: JSONValue?,
        maxPages: Int,
        client: XYZAXIAccountClient
    ) async throws -> LiveResult {
        let pageBudget = min(max(maxPages, 1), 8)
        var episodes: [Episode] = []
        var seen: [JSONValue] = initialCursor.map { [$0] } ?? []
        var currentCursor = initialCursor
        var anyRefreshed = false

        for index in 0..<pageBudget {
            let queryItems: [URLQueryItem]
            let payload: [String: JSONValue]?
            switch kind {
            case .hot, .trending, .new:
                queryItems = [URLQueryItem(name: "category", value: kind.category!)]
                payload = nil
            case .editor:
                queryItems = []
                if let currentCursor {
                    payload = ["loadMoreKey": currentCursor]
                } else {
                    payload = [:]
                }
            case .forYou:
                queryItems = []
                if let currentCursor {
                    payload = ["returnAll": .bool(false), "loadMoreKey": currentCursor]
                } else {
                    payload = ["returnAll": .bool(false)]
                }
            }

            let (json, refreshed) = try await client.performAuthenticatedRequest(
                operation: kind.operation,
                queryItems: queryItems,
                payload: payload
            )
            anyRefreshed = anyRefreshed || refreshed

            let page: ParsedPage
            do {
                page = try parsePage(kind, json: json)
            } catch {
                throw ExporterError.invalidResponseShape(operation: kind.operation.rawValue)
            }

            episodes += page.episodes
            if page.isChart {
                return LiveResult(
                    result: Result(episodes: episodes, stop: .complete, pages: 1, nextCursor: nil),
                    refreshed: anyRefreshed
                )
            }
            guard let next = page.loadMoreKey else {
                return LiveResult(
                    result: Result(episodes: episodes, stop: .complete, pages: index + 1, nextCursor: nil),
                    refreshed: anyRefreshed
                )
            }
            if seen.contains(next) {
                return LiveResult(
                    result: Result(episodes: episodes, stop: .cursorLoop, pages: index + 1, nextCursor: nil),
                    refreshed: anyRefreshed
                )
            }
            seen.append(next)
            if index + 1 == pageBudget {
                return LiveResult(
                    result: Result(episodes: episodes, stop: .budget, pages: index + 1, nextCursor: next),
                    refreshed: anyRefreshed
                )
            }
            currentCursor = next
        }

        return LiveResult(
            result: Result(episodes: episodes, stop: .budget, pages: pageBudget, nextCursor: currentCursor),
            refreshed: anyRefreshed
        )
    }
}

enum RecommendationsCommands {
    private static let commandHelp = "xyz-axi recommendations --help"

    struct ListRequest {
        let kind: Recommendations.Kind
        let cursor: JSONValue?
        let maxPages: Int
        let fields: [String]
    }

    static func helpValue(subcommand: String?) -> Value {
        let usage: String
        let description: String
        let options: [String]
        let examples: [String]

        switch subcommand {
        case "list":
            usage = "xyz-axi recommendations list --kind hot|trending|new|editor|for-you [--cursor TOKEN] [--max-pages N] [--fields f1,f2,...] [--format toon|json]"
            description = "Fetch Xiaoyuzhou episode recommendations across charts, editor picks, and personalized discovery feed with cursor-loop and 8-page budget guardrails"
            options = [
                "--kind hot|trending|new|editor|for-you: required recommendation source",
                "--cursor TOKEN: opaque pagination cursor returned as next_cursor (editor and for-you only)",
                "--max-pages N: page budget from 1 to 8 (default 1; charts are always 1 page)",
                "--fields LIST: comma-separated fields from eid,title,podcast_title,pub_date,duration_seconds,pid,description,rank (default eid,title,podcast_title,pub_date; rank applies to hot/trending/new charts only and is null for editor/for-you; description previews truncate at 1,000 characters)",
                "--format toon|json: select output format",
            ]
            examples = [
                "xyz-axi recommendations list --kind hot",
                "xyz-axi recommendations list --kind editor --max-pages 1",
                "xyz-axi recommendations list --kind for-you --format json",
            ]
        default:
            usage = "xyz-axi recommendations list --kind hot|trending|new|editor|for-you [options]"
            description = "Inspect Xiaoyuzhou recommended episodes across top charts, editor picks, and personalized feed"
            options = [
                "list: fetch recommended episodes for a required --kind",
                "--format toon|json: select output format",
            ]
            examples = [
                "xyz-axi recommendations list --help",
            ]
        }

        return .object([
            ("usage", .string(usage)),
            ("description", .string(description)),
            ("options", .array(options.map(Value.string))),
            ("examples", .array(examples.map(Value.string))),
        ])
    }

    static func parseList(_ args: [String]) throws -> ListRequest {
        guard args.count >= 2, args[0] == "recommendations" else {
            throw ExporterError.invalidArguments("Invalid recommendations command")
        }
        guard args[1] == "list" else {
            throw ExporterError.invalidArguments("Unknown recommendations subcommand")
        }

        var flags: [String: String] = [:]
        var i = 2
        while i < args.count {
            let flag = args[i]
            guard ["--kind", "--cursor", "--max-pages", "--fields"].contains(flag),
                  flags[flag] == nil,
                  i + 1 < args.count,
                  !args[i + 1].isEmpty,
                  !args[i + 1].hasPrefix("--")
            else {
                throw ExporterError.invalidArguments("Invalid option or missing value")
            }
            flags[flag] = args[i + 1]
            i += 2
        }

        guard let rawKind = flags["--kind"], let kind = Recommendations.Kind(rawValue: rawKind) else {
            throw ExporterError.invalidArguments("--kind requires hot, trending, new, editor, or for-you")
        }

        let cursor = try flags["--cursor"].map(CursorCodec.decode)
        if cursor != nil && !kind.supportsPagination {
            throw ExporterError.invalidArguments("--cursor is only supported for editor and for-you")
        }

        let maxPages: Int
        if let rawPages = flags["--max-pages"] {
            guard let parsedPages = Int(rawPages), (1...8).contains(parsedPages) else {
                throw ExporterError.invalidArguments("--max-pages requires 1 to 8")
            }
            if !kind.supportsPagination && parsedPages > 1 {
                throw ExporterError.invalidArguments("--max-pages > 1 is only supported for editor and for-you")
            }
            maxPages = parsedPages
        } else {
            maxPages = 1
        }

        let fields = try AXIEpisodeFields.parseFields(flags["--fields"], allowed: AXIEpisodeFields.recommendationsAllowed)
        return ListRequest(kind: kind, cursor: cursor, maxPages: maxPages, fields: fields)
    }

    static func handleHelp(remaining: [String], format: Format) -> Result? {
        AXICommandRunner.handleHelp(
            remaining: remaining,
            validSubcommands: ["list"],
            commandHelp: commandHelp,
            format: format,
            helpValue: helpValue
        )
    }

    static func run(
        remaining: [String],
        format: Format,
        dependencies: AuthServiceDependencies
    ) async -> Result {
        if let helpResult = handleHelp(remaining: remaining, format: format) {
            return helpResult
        }
        if remaining.count == 1 {
            return AXICommandRunner.validationError("Missing recommendations subcommand", commandHelp: commandHelp, format: format)
        }

        let request: ListRequest
        do {
            request = try parseList(remaining)
        } catch let err as ExporterError {
            if case .invalidArguments(let msg) = err {
                return AXICommandRunner.validationError(msg, commandHelp: commandHelp, format: format)
            }
            return AXICommandRunner.failureResult(err, commandHelp: commandHelp, format: format)
        } catch {
            return AXICommandRunner.validationError("Invalid recommendations arguments", commandHelp: commandHelp, format: format)
        }

        return await AXICommandRunner.withAuthenticatedClient(
            dependencies: dependencies,
            commandHelp: commandHelp,
            format: format
        ) { client in
            let live = try await Recommendations.fetchLive(
                kind: request.kind,
                initialCursor: request.cursor,
                maxPages: request.maxPages,
                client: client
            )
            let value = buildOutput(live: live, request: request)
            return Result(output: Renderer.render(value, format: format), exitCode: 0)
        }
    }

    static func buildOutput(live: Recommendations.LiveResult, request: ListRequest) -> Value {
        let result = live.result
        let nextCursor: String? = result.stop == .budget ? CursorCodec.encode(result.nextCursor) : nil
        let summaries = result.episodes.map(\.summary)
        let descriptionTruncated = AXIEpisodeFields.hasTruncatedDescription(fields: request.fields, summaries: summaries)
        let rows = summaries.enumerated().map { idx, summary in
            let rank = request.kind.supportsPagination ? nil : (idx + 1)
            return AXIEpisodeFields.renderRow(fields: request.fields, episode: summary, rank: rank)
        }

        var helpHints: [String] = []
        if result.stop == .cursorLoop {
            helpHints.append("Pagination stopped because the upstream cursor repeated; run `xyz-axi recommendations list --help`")
        } else if rows.isEmpty && nextCursor == nil {
            helpHints.append("No recommendations returned for kind \(request.kind.rawValue); try another --kind or run `xyz-axi recommendations list --help`")
        } else if nextCursor != nil {
            helpHints.append("Pass --cursor with next_cursor to fetch the next page, or --max-pages up to 8")
        } else {
            helpHints.append("End of recommendations for kind \(request.kind.rawValue); run `xyz-axi recommendations list --help`")
        }
        if descriptionTruncated {
            helpHints.append("One or more descriptions were truncated at 1,000 characters")
        }

        return .object([
            ("source", .string("recommendations")),
            ("kind", .string(request.kind.rawValue)),
            ("pages_fetched", .integer(result.pages)),
            ("stop_reason", .string(result.stop.apiValue)),
            ("returned", .integer(rows.count)),
            ("empty", .bool(rows.isEmpty)),
            ("has_more", .bool(nextCursor != nil)),
            ("next_cursor", nextCursor.map(Value.string) ?? .null),
            ("description_truncated", .bool(descriptionTruncated)),
            ("refreshed", .bool(live.refreshed)),
            ("rows", .array(rows)),
            ("help", .array(helpHints.map(Value.string))),
        ])
    }
}
