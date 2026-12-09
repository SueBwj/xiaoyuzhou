import Foundation
import XiaoyuzhouExporterCore

enum InboxCommands {
    private static let commandHelp = "xyz-axi inbox --help"

    struct ListRequest {
        let limit: Int
        let cursor: JSONValue?
        let fields: [String]
    }

    static func helpValue(subcommand: String?) -> Value {
        let usage: String
        let description: String
        let options: [String]
        let examples: [String]

        switch subcommand {
        case "list":
            usage = "xyz-axi inbox list [--limit N] [--cursor TOKEN] [--fields f1,f2,...] [--format toon|json]"
            description = "Fetch one page of subscription inbox updates from Xiaoyuzhou (POST /v2/inbox/list)"
            options = [
                "--limit N: requested page size, 1 to 100 (default 20)",
                "--cursor TOKEN: opaque pagination cursor returned as next_cursor",
                "--fields LIST: comma-separated fields from eid,title,podcast_title,pub_date,duration_seconds,pid,description (default eid,title,podcast_title,pub_date; description previews truncate at 1,000 characters)",
                "--format toon|json: select output format",
            ]
            examples = [
                "xyz-axi inbox list",
                "xyz-axi inbox list --limit 20 --fields eid,title,podcast_title,pub_date",
                "xyz-axi inbox list --format json",
            ]
        default:
            usage = "xyz-axi inbox list [options]"
            description = "Inspect subscription inbox updates for the authenticated Xiaoyuzhou account"
            options = [
                "list: fetch one paginated page of subscription updates",
                "--format toon|json: select output format",
            ]
            examples = [
                "xyz-axi inbox list --help",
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
        guard args.count >= 2, args[0] == "inbox" else {
            throw ExporterError.invalidArguments("Invalid inbox command")
        }
        guard args[1] == "list" else {
            throw ExporterError.invalidArguments("Unknown inbox subcommand")
        }

        var flags: [String: String] = [:]
        var i = 2
        while i < args.count {
            let flag = args[i]
            guard ["--limit", "--cursor", "--fields"].contains(flag),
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

        let limit: Int
        if let rawLimit = flags["--limit"] {
            guard let parsedLimit = Int(rawLimit), (1...100).contains(parsedLimit) else {
                throw ExporterError.invalidArguments("--limit requires 1 to 100")
            }
            limit = parsedLimit
        } else {
            limit = 20
        }

        let cursor = try flags["--cursor"].map(CursorCodec.decode)
        let fields = try AXIEpisodeFields.parseFields(flags["--fields"], allowed: AXIEpisodeFields.inboxAllowed)
        return ListRequest(limit: limit, cursor: cursor, fields: fields)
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
            return AXICommandRunner.validationError("Missing inbox subcommand", commandHelp: commandHelp, format: format)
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
            return AXICommandRunner.validationError("Invalid inbox arguments", commandHelp: commandHelp, format: format)
        }

        return await AXICommandRunner.withAuthenticatedClient(
            dependencies: dependencies,
            commandHelp: commandHelp,
            format: format
        ) { client in
            var payload: [String: JSONValue] = ["limit": .integer(request.limit)]
            if let cursor = request.cursor {
                payload["loadMoreKey"] = cursor
            }
            let (json, refreshed) = try await client.performAuthenticatedRequest(
                operation: .inboxList,
                payload: payload
            )
            let value = try buildOutput(json: json, request: request, refreshed: refreshed)
            return Result(output: Renderer.render(value, format: format), exitCode: 0)
        }
    }

    static func buildOutput(json: JSONValue, request: ListRequest, refreshed: Bool) throws -> Value {
        let page = try ResponseParsers.parsePaginatedEnvelope(json, source: XYZAXIOperation.inboxList.rawValue)
        var summaries: [AXIEpisodeSummary] = []
        summaries.reserveCapacity(page.entries.count)
        for entry in page.entries {
            guard let obj = entry.objectValue else {
                throw ExporterError.invalidResponseShape(operation: XYZAXIOperation.inboxList.rawValue)
            }
            summaries.append(try AXIEpisodeFields.parseEpisodeObject(obj, operation: XYZAXIOperation.inboxList.rawValue))
        }

        let nextCursor: String?
        let stopReason: String
        if let rawCursor = CursorCodec.normalizedCursor(page.rawCursor) {
            if let inputCursor = request.cursor, rawCursor == inputCursor {
                nextCursor = nil
                stopReason = "cursor_loop"
            } else {
                nextCursor = CursorCodec.encode(rawCursor)
                stopReason = nextCursor == nil ? "complete" : "more_available"
            }
        } else {
            nextCursor = nil
            stopReason = "complete"
        }

        let descriptionTruncated = AXIEpisodeFields.hasTruncatedDescription(fields: request.fields, summaries: summaries)
        let rows = summaries.map { AXIEpisodeFields.renderRow(fields: request.fields, episode: $0) }
        var helpHints: [String] = []
        if stopReason == "cursor_loop" {
            helpHints.append("Pagination stopped because the upstream cursor repeated; run `xyz-axi inbox list --help`")
        } else if rows.isEmpty && nextCursor == nil {
            helpHints.append("No subscription updates returned; run `xyz-axi recommendations list --kind hot` or `xyz-axi inbox list --help`")
        } else if nextCursor != nil {
            helpHints.append("Pass --cursor with next_cursor to fetch the next page, or run `xyz-axi inbox list --help`")
        } else {
            helpHints.append("End of available inbox updates; run `xyz-axi inbox list --help`")
        }
        if descriptionTruncated {
            helpHints.append("One or more descriptions were truncated at 1,000 characters")
        }

        return .object([
            ("source", .string("inbox")),
            ("requested_limit", .integer(request.limit)),
            ("returned", .integer(rows.count)),
            ("empty", .bool(rows.isEmpty)),
            ("has_more", .bool(nextCursor != nil)),
            ("next_cursor", nextCursor.map(Value.string) ?? .null),
            ("stop_reason", .string(stopReason)),
            ("description_truncated", .bool(descriptionTruncated)),
            ("refreshed", .bool(refreshed)),
            ("rows", .array(rows)),
            ("help", .array(helpHints.map(Value.string))),
        ])
    }
}
