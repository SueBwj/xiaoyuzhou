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
    private static let maxMutationPullPages = 20
    private static let maxPatchAttempts = 3
    private static let maxEpisodeDetailConcurrency = 4

    enum MutationAction: String, Sendable {
        case add
        case remove
    }

    struct QueuePullResult: Sendable {
        let episodeIDs: [String]
        let rawEpisodeIDs: [String]
        let hasMore: Bool
        let sha: String?
        let shaDrifted: Bool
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
        case "add":
            return .object([
                ("usage", .string("xyz-axi queue add <eid> [--format toon|json]")),
                ("description", .string("Idempotently add an episode to the account playback queue with sha optimistic locking")),
                ("options", .array([
                    .string("<eid>: required episode ID"),
                    .string("--format toon|json: select output format"),
                ])),
                ("examples", .array([
                    .string("xyz-axi queue add <eid>"),
                    .string("xyz-axi queue add <eid> --format json"),
                ])),
            ])
        case "remove":
            return .object([
                ("usage", .string("xyz-axi queue remove <eid> [--format toon|json]")),
                ("description", .string("Idempotently remove an episode from the account playback queue with sha optimistic locking")),
                ("options", .array([
                    .string("<eid>: required episode ID"),
                    .string("--format toon|json: select output format"),
                ])),
                ("examples", .array([
                    .string("xyz-axi queue remove <eid>"),
                    .string("xyz-axi queue remove <eid> --format json"),
                ])),
            ])
        default:
            return .object([
                ("usage", .string("xyz-axi queue <list|add|remove> [options]")),
                ("description", .string("Read or idempotently update the Xiaoyuzhou account playback queue")),
                ("options", .array([
                    .string("list: fetch /v1/playlist/pull, episode metadata, and playback progress"),
                    .string("add <eid>: idempotently prepend episode via /v1/playlist/patch with sha lock (no-op exit 0 if already queued)"),
                    .string("remove <eid>: idempotently remove episode via /v1/playlist/patch with sha lock (no-op exit 0 if absent)"),
                    .string("--format toon|json: select output format"),
                ])),
                ("examples", .array([
                    .string("xyz-axi queue list --help"),
                    .string("xyz-axi queue add --help"),
                    .string("xyz-axi queue remove --help"),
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
                || (args.count == 2 && ["list", "add", "remove"].contains(args[0]) && (args[1] == "--help" || args[1] == "-h"))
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

        guard let sub = args.first else {
            return AccountCommandSupport.validationError(
                "Missing queue subcommand",
                helpCommand: "xyz-axi queue --help",
                format: format
            )
        }

        switch sub {
        case "list":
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

        case "add", "remove":
            let action: MutationAction = sub == "add" ? .add : .remove
            let helpCommand = "xyz-axi queue \(sub) --help"
            let eid: String
            do {
                eid = try parseMutationArgs(args)
            } catch let err as AccountCommandSupport.Failure {
                if case .invalid(let msg) = err {
                    return AccountCommandSupport.validationError(msg, helpCommand: helpCommand, format: format)
                }
                return AccountCommandSupport.validationError("Invalid queue arguments", helpCommand: helpCommand, format: format)
            } catch {
                return AccountCommandSupport.validationError("Invalid queue arguments", helpCommand: helpCommand, format: format)
            }

            do {
                let (_, client) = try AccountCommandSupport.makeAccountClient(dependencies: dependencies)
                let value = try await executeMutation(client: client, action: action, eid: eid)
                return Result(output: Renderer.render(value, format: format), exitCode: 0)
            } catch {
                return AccountCommandSupport.errorResult(
                    error,
                    helpCommand: helpCommand,
                    format: format
                )
            }

        default:
            return AccountCommandSupport.validationError(
                "Unknown queue subcommand",
                helpCommand: "xyz-axi queue --help",
                format: format
            )
        }
    }

    private static func parseMutationArgs(_ args: [String]) throws -> String {
        guard args.count == 2 else {
            throw AccountCommandSupport.Failure.invalid("Expected `<eid>` for queue \(args.first ?? "mutation")")
        }
        return try AccountCommandSupport.validateEpisodeID(args[1])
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
        var rawOrderedIDs: [String] = []
        var seenIDs: Set<String> = []
        var currentCursor: JSONValue?
        var seenCursors: [JSONValue] = []
        var queueSha: String?
        var shaDrifted = false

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

            let shaField = FieldReader.string("sha", in: dataObj)
            guard shaField.valid else {
                throw ExporterError.invalidResponseShape(operation: XYZAXIOperation.playlistPull.rawValue)
            }
            if shaField.state == .present {
                guard let pageSha = AccountCommandSupport.trimmedNonEmpty(shaField.value) else {
                    throw ExporterError.invalidResponseShape(operation: XYZAXIOperation.playlistPull.rawValue)
                }
                if let existingSha = queueSha {
                    if existingSha != pageSha {
                        shaDrifted = true
                    }
                } else {
                    queueSha = pageSha
                }
            }

            var pageIDs: [String] = []
            for entry in listValues {
                guard let raw = entry.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !raw.isEmpty
                else {
                    throw ExporterError.invalidResponseShape(operation: XYZAXIOperation.playlistPull.rawValue)
                }
                pageIDs.append(raw)
                rawOrderedIDs.append(raw)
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
                return QueuePullResult(episodeIDs: orderedIDs, rawEpisodeIDs: rawOrderedIDs, hasMore: false, sha: queueSha, shaDrifted: shaDrifted)
            }
            if seenCursors.contains(next) {
                throw ExporterError.cursorAnomaly(
                    source: XYZAXIOperation.playlistPull.rawValue,
                    reason: "repeated_cursor"
                )
            }
            seenCursors.append(next)
            if page == maxPages {
                return QueuePullResult(episodeIDs: orderedIDs, rawEpisodeIDs: rawOrderedIDs, hasMore: true, sha: queueSha, shaDrifted: shaDrifted)
            }
            currentCursor = next
        }

        return QueuePullResult(episodeIDs: orderedIDs, rawEpisodeIDs: rawOrderedIDs, hasMore: false, sha: queueSha, shaDrifted: shaDrifted)
    }

    private static func pullQueueRequiringRevision(
        client: XYZAXIAccountClient
    ) async throws -> (episodeIDs: [String], rawEpisodeIDs: [String], sha: String, shaDrifted: Bool) {
        let pulled = try await pullQueue(client: client, maxPages: maxMutationPullPages)
        guard !pulled.hasMore else {
            throw ExporterError.cursorAnomaly(
                source: XYZAXIOperation.playlistPull.rawValue,
                reason: "queue_exceeds_max_pages"
            )
        }
        guard let sha = AccountCommandSupport.trimmedNonEmpty(pulled.sha) else {
            throw ExporterError.invalidResponseShape(operation: XYZAXIOperation.playlistPull.rawValue)
        }
        return (pulled.episodeIDs, pulled.rawEpisodeIDs, sha, pulled.shaDrifted)
    }

    private static func executeMutation(
        client: XYZAXIAccountClient,
        action: MutationAction,
        eid: String
    ) async throws -> Value {
        let wantPresent = (action == .add)
        for attempt in 1...maxPatchAttempts {
            let current = try await pullQueueRequiringRevision(client: client)
            if current.shaDrifted {
                continue
            }
            let isCurrentlyPresent = current.rawEpisodeIDs.contains(eid)
            if isCurrentlyPresent == wantPresent {
                return .object([
                    ("action", .string(action.rawValue)),
                    ("eid", .string(eid)),
                    ("status", .string("noop")),
                    ("in_queue", .bool(wantPresent)),
                    ("changed", .bool(false)),
                    ("queue_count", .integer(current.episodeIDs.count)),
                    ("sha", .string(current.sha)),
                ])
            }

            var ops: [JSONValue] = []
            switch action {
            case .add:
                ops.append(.object([
                    "action": .string("add"),
                    "item": .string(eid),
                    "pos": .integer(0),
                ]))
            case .remove:
                // Remove from highest raw index downward so lower indices remain valid within one patch.
                for (index, item) in current.rawEpisodeIDs.enumerated().reversed() where item == eid {
                    ops.append(.object([
                        "action": .string("rem"),
                        "item": .string(eid),
                        "pos": .integer(index),
                    ]))
                }
            }

            let requestID = UUID().uuidString.uppercased()
            let patchRoot: JSONValue
            do {
                (patchRoot, _) = try await client.performAuthenticatedRequest(
                    operation: .playlistPatch,
                    payload: [
                        "id": .string(requestID),
                        "base": .string(current.sha),
                        "ops": .array(ops),
                    ]
                )
            } catch let err as ExporterError {
                if case .httpFailure(operation: XYZAXIOperation.playlistPatch.rawValue, status: 409) = err {
                    continue
                }
                throw err
            }

            guard let dataObj = patchRoot.objectValue?["data"]?.objectValue,
                  let kind = dataObj["kind"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            else {
                throw ExporterError.invalidResponseShape(operation: XYZAXIOperation.playlistPatch.rawValue)
            }

            if kind == "FIX" || kind == "REJECT" {
                continue
            }
            guard kind == "ACK" else {
                throw ExporterError.invalidResponseShape(operation: XYZAXIOperation.playlistPatch.rawValue)
            }

            let ackID = AccountCommandSupport.trimmedNonEmpty(dataObj["id"]?.stringValue)
            let ackSha = AccountCommandSupport.trimmedNonEmpty(dataObj["sha"]?.stringValue)
            guard ackID == requestID, ackSha != nil else {
                throw ExporterError.invalidResponseShape(operation: XYZAXIOperation.playlistPatch.rawValue)
            }

            let confirmed = try await pullQueueRequiringRevision(client: client)
            if confirmed.shaDrifted {
                throw ExporterError.mutationUnconfirmed(
                    operation: XYZAXIOperation.playlistPatch.rawValue,
                    reason: "readback_sha_drifted"
                )
            }
            guard confirmed.rawEpisodeIDs.contains(eid) == wantPresent else {
                throw ExporterError.mutationUnconfirmed(
                    operation: XYZAXIOperation.playlistPatch.rawValue,
                    reason: "readback_mismatch"
                )
            }

            return .object([
                ("action", .string(action.rawValue)),
                ("eid", .string(eid)),
                ("status", .string(wantPresent ? "added" : "removed")),
                ("in_queue", .bool(wantPresent)),
                ("changed", .bool(true)),
                ("verified", .bool(true)),
                ("attempts", .integer(attempt)),
                ("queue_count", .integer(confirmed.episodeIDs.count)),
                ("sha", .string(confirmed.sha)),
            ])
        }

        throw ExporterError.playlistConflict(attempts: maxPatchAttempts)
    }

    private static func fetchEpisodesMetadata(
        client: XYZAXIAccountClient,
        episodeIDs: [String]
    ) async throws -> [String: AccountCommandSupport.EpisodeMetadata] {
        var results: [String: AccountCommandSupport.EpisodeMetadata] = [:]
        var offset = 0
        while offset < episodeIDs.count {
            let end = min(offset + maxEpisodeDetailConcurrency, episodeIDs.count)
            let chunk = Array(episodeIDs[offset..<end])
            offset = end

            try await withThrowingTaskGroup(of: AccountCommandSupport.EpisodeMetadata.self) { group in
                for eid in chunk {
                    group.addTask {
                        try await AccountCommandSupport.fetchSingleEpisode(client: client, eid: eid)
                    }
                }
                for try await meta in group {
                    results[meta.eid] = meta
                }
            }
        }
        return results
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
