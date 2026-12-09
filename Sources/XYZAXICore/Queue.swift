import Foundation
import XiaoyuzhouExporterCore

enum QueueCommands {
    static let defaultFields = ["eid", "title", "podcast_title", "remaining_seconds"]
    static let allowedFields = [
        "eid",
        "title",
        "podcast_title",
        "remaining_seconds",
        "progress_seconds",
        "progress_status",
        "duration_seconds",
    ]
    private static let maxPullPages = 5
    private static let maxEpisodeDetailConcurrency = 4

    struct QueuePullResult: Sendable {
        let episodeIDs: [String]
        let hasMore: Bool
    }

    struct EpisodeMetadata: Sendable {
        let eid: String
        let pid: String?
        let title: String?
        let podcastTitle: String?
        let durationSeconds: Int?
    }

    static func helpValue(subcommand: String?) -> Value {
        switch subcommand {
        case "list":
            return .object([
                ("usage", .string("xyz-axi queue list [--limit N] [--fields ...] [--format toon|json]")),
                ("description", .string("List episodes in the account playback queue with remaining duration")),
                ("options", .array([
                    .string("--limit N: episodes to resolve and return, 1 to 100 (default 20)"),
                    .string("--fields LIST: comma-separated fields (default: eid,title,podcast_title,remaining_seconds; also progress_seconds,progress_status,duration_seconds)"),
                    .string("--format toon|json: select output format"),
                ])),
                ("examples", .array([
                    .string("xyz-axi queue list"),
                    .string("xyz-axi queue list --limit 10 --format json"),
                ])),
            ])
        default:
            return .object([
                ("usage", .string("xyz-axi queue list [options]")),
                ("description", .string("Read the Xiaoyuzhou account playback queue")),
                ("options", .array([
                    .string("list: fetch /v1/playlist/pull, episode metadata, and playback progress"),
                    .string("--format toon|json: select output format"),
                ])),
                ("examples", .array([
                    .string("xyz-axi queue list --help"),
                    .string("xyz-axi queue list"),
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
                || (args.count == 2 && args[0] == "list" && (args[1] == "--help" || args[1] == "-h"))
            guard validHelp else {
                return AccountCommandSupport.validationError(
                    "Invalid help arguments",
                    helpCommand: "xyz-axi queue --help",
                    format: format
                )
            }
            let sub = args.count == 2 ? args[0] : nil
            return Result(output: Renderer.render(helpValue(subcommand: sub), format: format), exitCode: 0)
        }

        let request: (limit: Int, fields: [String])
        do {
            request = try parseListArgs(args)
        } catch let err as AccountCommandSupport.Failure {
            if case .invalid(let msg) = err {
                return AccountCommandSupport.validationError(msg, helpCommand: "xyz-axi queue list --help", format: format)
            }
            return AccountCommandSupport.validationError("Invalid queue arguments", helpCommand: "xyz-axi queue list --help", format: format)
        } catch {
            return AccountCommandSupport.validationError("Invalid queue arguments", helpCommand: "xyz-axi queue list --help", format: format)
        }

        do {
            let (_, client) = try AccountCommandSupport.makeAccountClient(dependencies: dependencies)
            let (value, exitCode) = try await executeList(
                client: client,
                limit: request.limit,
                fields: request.fields
            )
            return Result(output: Renderer.render(value, format: format), exitCode: exitCode)
        } catch {
            return AccountCommandSupport.errorResult(
                error,
                helpCommand: "xyz-axi queue list --help",
                format: format
            )
        }
    }

    private static func parseListArgs(_ args: [String]) throws -> (limit: Int, fields: [String]) {
        guard let sub = args.first, sub == "list" else {
            throw AccountCommandSupport.Failure.invalid("Unknown queue subcommand")
        }
        var flags: [String: String] = [:]
        var i = 1
        while i < args.count {
            let flag = args[i]
            guard ["--limit", "--fields"].contains(flag),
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
            limit = 20
        }
        let fields = try AccountCommandSupport.parseFields(
            flags["--fields"],
            defaultFields: defaultFields,
            allowedFields: allowedFields
        )
        return (limit, fields)
    }

    static func pullQueue(client: XYZAXIAccountClient, maxPages: Int = maxPullPages) async throws -> QueuePullResult {
        var orderedIDs: [String] = []
        var seenIDs: Set<String> = []
        var currentCursor: JSONValue?
        var seenCursors: [JSONValue] = []

        for page in 1...maxPages {
            let payload: [String: JSONValue]
            if let currentCursor {
                payload = ["loadMoreKey": currentCursor]
            } else {
                payload = [:]
            }

            let (root, _) = try await client.performAuthenticatedRequest(
                operation: .playlistPull,
                payload: payload
            )
            guard let obj = root.objectValue,
                  let dataObj = obj["data"]?.objectValue,
                  let listValues = dataObj["list"]?.arrayValue
            else {
                throw ExporterError.invalidResponseShape(operation: XYZAXIOperation.playlistPull.rawValue)
            }

            var pageIDs: [String] = []
            for entry in listValues {
                guard let raw = entry.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !raw.isEmpty
                else {
                    throw ExporterError.invalidResponseShape(operation: XYZAXIOperation.playlistPull.rawValue)
                }
                pageIDs.append(raw)
                if seenIDs.insert(raw).inserted {
                    orderedIDs.append(raw)
                }
            }

            let rawCursor = obj["loadMoreKey"]
            let nextCursor: JSONValue?
            if let rawCursor, rawCursor != .null {
                if case .string(let s) = rawCursor, s.isEmpty {
                    nextCursor = nil
                } else {
                    nextCursor = rawCursor
                }
            } else {
                nextCursor = nil
            }

            if pageIDs.isEmpty, nextCursor != nil {
                throw ExporterError.cursorAnomaly(
                    source: XYZAXIOperation.playlistPull.rawValue,
                    reason: "empty_page_with_continuation_cursor"
                )
            }

            guard let next = nextCursor else {
                return QueuePullResult(episodeIDs: orderedIDs, hasMore: false)
            }
            if seenCursors.contains(next) {
                throw ExporterError.cursorAnomaly(
                    source: XYZAXIOperation.playlistPull.rawValue,
                    reason: "repeated_cursor"
                )
            }
            seenCursors.append(next)
            if page == maxPages {
                return QueuePullResult(episodeIDs: orderedIDs, hasMore: true)
            }
            currentCursor = next
        }

        return QueuePullResult(episodeIDs: orderedIDs, hasMore: false)
    }

    private static func fetchEpisodesMetadata(
        client: XYZAXIAccountClient,
        episodeIDs: [String]
    ) async throws -> [String: EpisodeMetadata] {
        var results: [String: EpisodeMetadata] = [:]
        var offset = 0
        while offset < episodeIDs.count {
            let end = min(offset + maxEpisodeDetailConcurrency, episodeIDs.count)
            let chunk = Array(episodeIDs[offset..<end])
            offset = end

            try await withThrowingTaskGroup(of: EpisodeMetadata.self) { group in
                for eid in chunk {
                    group.addTask {
                        try await fetchSingleEpisode(client: client, eid: eid)
                    }
                }
                for try await meta in group {
                    results[meta.eid] = meta
                }
            }
        }
        return results
    }

    private static func fetchSingleEpisode(
        client: XYZAXIAccountClient,
        eid: String
    ) async throws -> EpisodeMetadata {
        let (root, _) = try await client.performAuthenticatedRequest(
            operation: .episodeGet,
            queryItems: [URLQueryItem(name: "eid", value: eid)]
        )
        guard let episodeObj = root.objectValue?["data"]?.objectValue else {
            throw ExporterError.invalidResponseShape(operation: XYZAXIOperation.episodeGet.rawValue)
        }
        let returnedID = episodeObj["eid"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard returnedID == eid else {
            throw ExporterError.invalidResponseShape(operation: XYZAXIOperation.episodeGet.rawValue)
        }

        let directPid = FieldReader.string("pid", in: episodeObj)
        let podcastObj = episodeObj["podcast"]?.objectValue
        let nestedPid = podcastObj.map { FieldReader.string("pid", in: $0) }
        let pid: String?
        if let d = directPid.value, !d.isEmpty {
            if let n = nestedPid?.value, !n.isEmpty, d != n {
                throw ExporterError.invalidResponseShape(operation: XYZAXIOperation.episodeGet.rawValue)
            }
            pid = d
        } else {
            pid = nestedPid?.value
        }

        let titleField = FieldReader.string("title", in: episodeObj)
        let podcastTitleField = podcastObj.map { FieldReader.string("title", in: $0) }
        let durationField = FieldReader.nonNegativeInt("duration", in: episodeObj)
        guard titleField.valid, podcastTitleField?.valid ?? true, durationField.valid else {
            throw ExporterError.invalidResponseShape(operation: XYZAXIOperation.episodeGet.rawValue)
        }

        return EpisodeMetadata(
            eid: eid,
            pid: pid,
            title: AccountCommandSupport.sanitizeInlineText(titleField.value),
            podcastTitle: AccountCommandSupport.sanitizeInlineText(podcastTitleField?.value),
            durationSeconds: durationField.state == .present ? durationField.value : nil
        )
    }

    private static func executeList(
        client: XYZAXIAccountClient,
        limit: Int,
        fields: [String]
    ) async throws -> (Value, Int32) {
        let pulled = try await pullQueue(client: client)
        let selectedIDs = Array(pulled.episodeIDs.prefix(limit))
        let truncated = pulled.episodeIDs.count > selectedIDs.count || pulled.hasMore

        guard !selectedIDs.isEmpty else {
            let emptyValue: Value = .object([
                ("source", .string("account")),
                ("returned", .integer(0)),
                ("queue_count", .integer(0)),
                ("truncated", .bool(false)),
                ("progress_coverage", .string("complete")),
                ("rows", .array([])),
                ("help", .array([.string("Playback queue is empty")])),
            ])
            return (emptyValue, 0)
        }

        let metadataByID = try await fetchEpisodesMetadata(client: client, episodeIDs: selectedIDs)
        let progressSummary = try await AccountCommandSupport.fetchPlaybackProgress(
            client: client,
            episodes: selectedIDs.map { ($0, metadataByID[$0]?.pid) }
        )

        let rowValues: [Value] = selectedIDs.map { eid in
            let meta = metadataByID[eid]
            let progress = progressSummary.byEpisodeID[eid]
            let status = progress?.status ?? "unknown"

            let remainingValue: Value
            if let duration = meta?.durationSeconds,
               status == "present",
               let played = progress?.seconds?.flooredInt
            {
                remainingValue = .integer(max(0, duration - played))
            } else {
                remainingValue = .null
            }

            let values: [String: Value] = [
                "eid": .string(eid),
                "title": meta?.title.map(Value.string) ?? .null,
                "podcast_title": meta?.podcastTitle.map(Value.string) ?? .null,
                "remaining_seconds": remainingValue,
                "progress_seconds": progress?.value ?? .null,
                "progress_status": .string(status),
                "duration_seconds": meta?.durationSeconds.map(Value.integer) ?? .null,
            ]
            return .object(fields.map { ($0, values[$0]!) })
        }

        var pairs: [(String, Value)] = [
            ("source", .string("account")),
            ("returned", .integer(rowValues.count)),
            ("queue_count", .integer(pulled.episodeIDs.count)),
            ("truncated", .bool(truncated)),
            ("progress_coverage", .string(progressSummary.coverage)),
            ("rows", .array(rowValues)),
        ]
        if truncated {
            pairs.append(("help", .array([.string("Increase --limit up to 100 to view more queued episodes")])))
        }

        return (.object(pairs), progressSummary.coverage == "complete" ? 0 : 1)
    }
}
