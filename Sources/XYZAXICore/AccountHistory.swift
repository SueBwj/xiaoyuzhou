import Foundation
import XiaoyuzhouExporterCore

enum AccountHistoryCommands {
    static let defaultFields = ["eid", "title", "podcast_title", "progress_seconds"]
    static let allowedFields = [
        "eid",
        "title",
        "podcast_title",
        "progress_seconds",
        "progress_status",
        "duration_seconds",
        "is_finished",
        "played_at",
    ]
    private static let maxListPages = 5

    private struct ParsedHistoryRequest {
        enum Action: String {
            case list
            case recent
            case summary
        }

        let action: Action
        let limit: Int
        let cursor: String?
        let maxPages: Int
        let fields: [String]
    }

    static func helpValue(subcommand: String?) -> Value {
        switch subcommand {
        case "list":
            return .object([
                ("usage", .string("xyz-axi history list [--limit N] [--cursor TOKEN] [--fields ...] | --input <file> [--limit N] [--fields ...]")),
                ("description", .string("List Xiaoyuzhou account listening history (or read an explicit local 1.0.0 export with --input)")),
                ("options", .array([
                    .string("--limit N: rows to return, 1 to 100 (default 20)"),
                    .string("--cursor TOKEN: opaque pagination cursor for account mode (mutually exclusive with --input)"),
                    .string("--fields LIST: comma-separated fields (account default: eid,title,podcast_title,progress_seconds; also progress_status,duration_seconds,is_finished,played_at)"),
                    .string("--input FILE: read an explicit local 1.0.0 export JSON file instead of the account"),
                    .string("--format toon|json: select output format"),
                ])),
                ("examples", .array([
                    .string("xyz-axi history list"),
                    .string("xyz-axi history list --limit 10 --format json"),
                    .string("xyz-axi history list --input export.json"),
                ])),
            ])
        case "recent":
            return .object([
                ("usage", .string("xyz-axi history recent [--fields ...] | --input <file> [--fields ...]")),
                ("description", .string("Show the most recent listening history entry and its saved playback progress")),
                ("options", .array([
                    .string("--fields LIST: comma-separated fields (account default: eid,title,podcast_title,progress_seconds)"),
                    .string("--input FILE: read an explicit local 1.0.0 export JSON file instead of the account"),
                    .string("--format toon|json: select output format"),
                ])),
                ("examples", .array([
                    .string("xyz-axi history recent"),
                    .string("xyz-axi history recent --format json"),
                    .string("xyz-axi history recent --input export.json"),
                ])),
            ])
        case "summary":
            return .object([
                ("usage", .string("xyz-axi history summary [--max-pages N] | --input <file>")),
                ("description", .string("Summarize distinct episodes, podcasts, duplicates, and coverage across fetched history pages (or a local export)")),
                ("options", .array([
                    .string("--max-pages N: account pages to summarize, 1 to 20 (default 2)"),
                    .string("--input FILE: summarize an explicit local 1.0.0 export JSON file instead of the account"),
                    .string("--format toon|json: select output format"),
                ])),
                ("examples", .array([
                    .string("xyz-axi history summary"),
                    .string("xyz-axi history summary --max-pages 2 --format json"),
                    .string("xyz-axi history summary --input export.json"),
                ])),
            ])
        default:
            return .object([
                ("usage", .string("xyz-axi history <list|recent|summary> [options]")),
                ("description", .string("Read account listening history with playback progress (or a local 1.0.0 export via --input)")),
                ("options", .array([
                    .string("list: paginated listening history (--limit 20, --cursor, --fields, or --input)"),
                    .string("recent: first listening history entry (--fields, or --input)"),
                    .string("summary: episode and podcast counts across sampled pages (--max-pages 2, or --input)"),
                    .string("--format toon|json: select output format"),
                ])),
                ("examples", .array([
                    .string("xyz-axi history list --help"),
                    .string("xyz-axi history recent --help"),
                    .string("xyz-axi history summary --help"),
                ])),
            ])
        }
    }

    static func run(
        remaining: [String],
        format: Format,
        dependencies: AuthServiceDependencies
    ) async -> Result {
        let args = Array(remaining.dropFirst())
        if args.contains("--help") || args.contains("-h") {
            let validHelp = args == ["--help"] || args == ["-h"]
                || (args.count == 2 && ["list", "recent", "summary"].contains(args[0]) && (args[1] == "--help" || args[1] == "-h"))
            guard validHelp else {
                return AccountCommandSupport.validationError(
                    "Invalid help arguments",
                    helpCommand: "xyz-axi history --help",
                    format: format
                )
            }
            let sub = args.count == 2 ? args[0] : nil
            return Result(output: Renderer.render(helpValue(subcommand: sub), format: format), exitCode: 0)
        }

        if remaining.contains("--input") {
            let hasIncompatibleOnlineFlag = remaining.contains("--cursor") || remaining.contains("--max-pages")
            if hasIncompatibleOnlineFlag {
                return AccountCommandSupport.validationError(
                    "--input cannot be combined with online pagination options",
                    helpCommand: "xyz-axi history --help",
                    format: format
                )
            }
            do {
                let (value, status) = try remaining.dropFirst().first == "summary"
                    ? History.summary(remaining)
                    : History.run(History.parse(remaining))
                return Result(output: Renderer.render(value, format: format), exitCode: status)
            } catch History.Failure.invalid(let message) {
                return AccountCommandSupport.validationError(
                    message,
                    helpCommand: "xyz-axi history --help",
                    format: format
                )
            } catch {
                let message: String
                if case History.Failure.io(let detail) = error {
                    message = detail
                } else {
                    message = "History operation failed"
                }
                return Result(
                    output: Renderer.render(
                        .object([("error", .string(message)), ("code", .string("LOCAL_IO_ERROR"))]),
                        format: format
                    ),
                    exitCode: 1
                )
            }
        }

        let request: ParsedHistoryRequest
        do {
            request = try parseOnline(remaining)
        } catch let err as AccountCommandSupport.Failure {
            if case .invalid(let msg) = err {
                return AccountCommandSupport.validationError(msg, helpCommand: "xyz-axi history --help", format: format)
            }
            return AccountCommandSupport.validationError("Invalid arguments", helpCommand: "xyz-axi history --help", format: format)
        } catch {
            return AccountCommandSupport.validationError("Invalid arguments", helpCommand: "xyz-axi history --help", format: format)
        }

        let helpCmd = "xyz-axi history \(request.action.rawValue) --help"
        do {
            let (_, client) = try AccountCommandSupport.makeAccountClient(dependencies: dependencies)
            switch request.action {
            case .list:
                let (value, exitCode) = try await executeList(client: client, request: request)
                return Result(output: Renderer.render(value, format: format), exitCode: exitCode)
            case .recent:
                let (value, exitCode) = try await executeRecent(client: client, fields: request.fields)
                return Result(output: Renderer.render(value, format: format), exitCode: exitCode)
            case .summary:
                let value = try await executeSummary(client: client, maxPages: request.maxPages)
                return Result(output: Renderer.render(value, format: format), exitCode: 0)
            }
        } catch {
            return AccountCommandSupport.errorResult(error, helpCommand: helpCmd, format: format)
        }
    }

    private static func parseOnline(_ args: [String]) throws -> ParsedHistoryRequest {
        guard args.count >= 2, args[0] == "history",
              let action = ParsedHistoryRequest.Action(rawValue: args[1])
        else {
            throw AccountCommandSupport.Failure.invalid("Unknown history command")
        }

        let allowedFlags: Set<String> = switch action {
        case .list: ["--limit", "--cursor", "--fields"]
        case .recent: ["--fields"]
        case .summary: ["--max-pages"]
        }

        var flags: [String: String] = [:]
        var i = 2
        while i < args.count {
            let flag = args[i]
            guard allowedFlags.contains(flag),
                  flags[flag] == nil,
                  i + 1 < args.count,
                  !args[i + 1].isEmpty,
                  !args[i + 1].hasPrefix("--")
            else {
                throw AccountCommandSupport.Failure.invalid("Invalid option or missing value")
            }
            flags[flag] = args[i + 1]
            i += 2
        }

        let limit: Int
        if let rawLimit = flags["--limit"] {
            limit = try AccountCommandSupport.parseBoundedInt(rawLimit, flag: "--limit", range: 1...100)
        } else {
            limit = action == .recent ? 1 : 20
        }

        let maxPages: Int
        if let rawMaxPages = flags["--max-pages"] {
            maxPages = try AccountCommandSupport.parseBoundedInt(rawMaxPages, flag: "--max-pages", range: 1...20)
        } else {
            maxPages = 2
        }

        let cursor: String?
        if let rawCursor = flags["--cursor"] {
            let trimmed = rawCursor.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                throw AccountCommandSupport.Failure.invalid("--cursor must not be empty")
            }
            cursor = trimmed
        } else {
            cursor = nil
        }

        let fields = try AccountCommandSupport.parseFields(
            flags["--fields"],
            defaultFields: defaultFields,
            allowedFields: allowedFields
        )

        return ParsedHistoryRequest(
            action: action,
            limit: limit,
            cursor: cursor,
            maxPages: maxPages,
            fields: fields
        )
    }

    private static func fetchHistoryPages(
        client: XYZAXIAccountClient,
        initialCursor: String?,
        maxPages: Int,
        targetRowCount: Int?
    ) async throws -> (rows: [PlayHistoryRecord], pagesFetched: Int, nextCursor: String?, exhausted: Bool) {
        var rows: [PlayHistoryRecord] = []
        var pagesFetched = 0
        var currentCursor = initialCursor
        var seenCursors: Set<String> = []
        if let initialCursor {
            seenCursors.insert(initialCursor)
        }
        var episodeOccurrences: [String: Int] = [:]

        for page in 1...maxPages {
            let payload: [String: JSONValue] = currentCursor.map { ["loadMoreKey": .string($0)] } ?? [:]
            let (root, _) = try await client.performAuthenticatedRequest(
                operation: .historyList,
                payload: payload
            )

            let parsedPage = try ResponseParsers.parsePaginatedEnvelope(
                root,
                source: XYZAXIOperation.historyList.rawValue
            )
            let nextCursor = try AccountCommandSupport.parseStringCursor(
                parsedPage.rawCursor,
                operation: XYZAXIOperation.historyList.rawValue
            )

            var pageRows: [PlayHistoryRecord] = []
            pageRows.reserveCapacity(parsedPage.entries.count)
            for entry in parsedPage.entries {
                let idx = rows.count + pageRows.count + 1
                let record = try ResponseParsers.parsePlayHistoryEntry(
                    entry,
                    sourceIndex: idx,
                    episodeOccurrences: &episodeOccurrences,
                    source: XYZAXIOperation.historyList.rawValue
                )
                pageRows.append(record)
            }

            if pageRows.isEmpty, nextCursor != nil {
                throw ExporterError.cursorAnomaly(
                    source: XYZAXIOperation.historyList.rawValue,
                    reason: "empty_page_with_continuation_cursor"
                )
            }

            rows.append(contentsOf: pageRows)
            pagesFetched += 1

            guard let next = nextCursor else {
                return (rows: rows, pagesFetched: pagesFetched, nextCursor: nil, exhausted: true)
            }
            if next == currentCursor || !seenCursors.insert(next).inserted {
                throw ExporterError.cursorAnomaly(
                    source: XYZAXIOperation.historyList.rawValue,
                    reason: "repeated_cursor"
                )
            }
            if let targetRowCount, rows.count >= targetRowCount {
                return (rows: rows, pagesFetched: pagesFetched, nextCursor: next, exhausted: false)
            }
            if page == maxPages {
                return (rows: rows, pagesFetched: pagesFetched, nextCursor: next, exhausted: false)
            }
            currentCursor = next
        }

        return (rows: rows, pagesFetched: pagesFetched, nextCursor: currentCursor, exhausted: currentCursor == nil)
    }

    static func buildHistoryRowValue(
        record: PlayHistoryRecord,
        progress: AccountCommandSupport.ResolvedProgress?,
        fields: [String]
    ) -> Value {
        let status: String = progress?.status ?? "unknown"
        let progressVal: Value = progress?.value ?? .null
        let playedAtVal: Value = progress?.playedAt.map(Value.string) ?? .null
        let titleVal: Value = AccountCommandSupport.sanitizeInlineText(record.title).map(Value.string) ?? .null
        let podcastTitleVal: Value = AccountCommandSupport.sanitizeInlineText(record.podcastTitle).map(Value.string) ?? .null
        let eidVal: Value = AccountCommandSupport.sanitizeInlineText(record.eid).map(Value.string) ?? .null

        let values: [String: Value] = [
            "eid": eidVal,
            "title": titleVal,
            "podcast_title": podcastTitleVal,
            "progress_seconds": progressVal,
            "progress_status": .string(status),
            "duration_seconds": record.durationSeconds.map(Value.integer) ?? .null,
            "is_finished": record.isFinished.map(Value.bool) ?? .null,
            "played_at": playedAtVal,
        ]
        return .object(fields.map { ($0, values[$0]!) })
    }

    private static func executeList(
        client: XYZAXIAccountClient,
        request: ParsedHistoryRequest
    ) async throws -> (Value, Int32) {
        let pageResult = try await fetchHistoryPages(
            client: client,
            initialCursor: request.cursor,
            maxPages: maxListPages,
            targetRowCount: request.limit
        )
        let selected = Array(pageResult.rows.prefix(request.limit))
        let slicedMidPage = pageResult.rows.count > selected.count
        let hasMore = !pageResult.exhausted || slicedMidPage
        let exposedCursor: Value = slicedMidPage ? .null : (pageResult.nextCursor.map(Value.string) ?? .null)

        let progressSummary = try await AccountCommandSupport.fetchPlaybackProgress(
            client: client,
            episodes: selected.map { ($0.eid, $0.pid) }
        )

        let rowValues: [Value] = selected.map { record in
            let key = record.eid?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let resolved = key.isEmpty ? nil : progressSummary.byEpisodeID[key]
            return buildHistoryRowValue(record: record, progress: resolved, fields: request.fields)
        }

        var pairs: [(String, Value)] = [
            ("source", .string("account")),
            ("returned", .integer(rowValues.count)),
            ("has_more", .bool(hasMore)),
            ("next_cursor", exposedCursor),
            ("truncated", .bool(slicedMidPage)),
            ("history_coverage", .string(hasMore ? "partial" : "complete")),
            ("progress_coverage", .string(progressSummary.coverage)),
            ("rows", .array(rowValues)),
        ]
        var helpHints: [String] = []
        if rowValues.isEmpty {
            helpHints.append("No listening history found on this account")
        } else if slicedMidPage {
            helpHints.append("Increase --limit up to 100 to view more entries")
        } else if pageResult.nextCursor != nil {
            helpHints.append("Pass --cursor <next_cursor> to fetch the next page")
        }
        if !helpHints.isEmpty {
            pairs.append(("help", .array(helpHints.map(Value.string))))
        }

        return (.object(pairs), progressSummary.coverage == "complete" ? 0 : 1)
    }

    private static func executeRecent(
        client: XYZAXIAccountClient,
        fields: [String]
    ) async throws -> (Value, Int32) {
        let pageResult = try await fetchHistoryPages(
            client: client,
            initialCursor: nil,
            maxPages: 1,
            targetRowCount: nil
        )
        let selected = Array(pageResult.rows.prefix(1))
        let hasMore = !pageResult.exhausted || pageResult.rows.count > 1

        let progressSummary: AccountCommandSupport.ProgressBatchSummary
        if let first = selected.first,
           let eid = first.eid?.trimmingCharacters(in: .whitespacesAndNewlines),
           !eid.isEmpty
        {
            progressSummary = try await AccountCommandSupport.fetchPlaybackProgress(
                client: client,
                episodes: [(eid, first.pid)]
            )
        } else {
            progressSummary = AccountCommandSupport.ProgressBatchSummary(byEpisodeID: [:], coverage: "complete")
        }

        let rowValues: [Value] = selected.map { record in
            let key = record.eid?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let resolved = key.isEmpty ? nil : progressSummary.byEpisodeID[key]
            return buildHistoryRowValue(record: record, progress: resolved, fields: fields)
        }

        var pairs: [(String, Value)] = [
            ("source", .string("account")),
            ("returned", .integer(rowValues.count)),
            ("has_more", .bool(hasMore)),
            ("progress_coverage", .string(progressSummary.coverage)),
            ("rows", .array(rowValues)),
        ]
        if rowValues.isEmpty {
            pairs.append(("help", .array([.string("No listening history found on this account")])))
        } else {
            pairs.append(("help", .array([.string("Run `xyz-axi history list` for more entries")])))
        }

        return (.object(pairs), progressSummary.coverage == "complete" ? 0 : 1)
    }

    private static func executeSummary(
        client: XYZAXIAccountClient,
        maxPages: Int
    ) async throws -> Value {
        let pageResult = try await fetchHistoryPages(
            client: client,
            initialCursor: nil,
            maxPages: maxPages,
            targetRowCount: nil
        )

        func counts(_ ids: [String?]) -> (distinct: Int, missing: Int, duplicates: Int) {
            var seen = Set<String>()
            var missing = 0
            var duplicates = 0
            for raw in ids {
                guard let id = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else {
                    missing += 1
                    continue
                }
                if !seen.insert(id).inserted {
                    duplicates += 1
                }
            }
            return (seen.count, missing, duplicates)
        }

        let episodes = counts(pageResult.rows.map(\.eid))
        let podcasts = counts(pageResult.rows.map(\.pid))

        return .object([
            ("source", .string("account")),
            ("pages_fetched", .integer(pageResult.pagesFetched)),
            ("max_pages", .integer(maxPages)),
            ("history_count", .integer(pageResult.rows.count)),
            ("distinct_episode_count", .integer(episodes.distinct)),
            ("missing_episode_id_count", .integer(episodes.missing)),
            ("duplicate_episode_id_count", .integer(episodes.duplicates)),
            ("distinct_podcast_count", .integer(podcasts.distinct)),
            ("missing_podcast_id_count", .integer(podcasts.missing)),
            ("duplicate_podcast_id_count", .integer(podcasts.duplicates)),
            ("has_more", .bool(!pageResult.exhausted)),
            ("history_coverage", .string(pageResult.exhausted ? "complete" : "partial")),
            ("help", .array([.string("Run `xyz-axi stats` for account lifetime listening totals")])),
        ])
    }
}
