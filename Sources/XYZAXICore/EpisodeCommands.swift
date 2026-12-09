import Foundation
import XiaoyuzhouExporterCore

enum EpisodeCommands {
    enum Failure: Error, Equatable {
        case invalid(String)
    }

    enum CommentOrder: String, Sendable {
        case hot
        case time
        case timestamp

        var apiValue: String {
            rawValue.uppercased()
        }
    }

    struct ViewRequest: Sendable, Equatable {
        let eid: String
        let full: Bool
    }

    struct CommentsRequest: Sendable, Equatable {
        let eid: String
        let limit: Int
        let order: CommentOrder
        let cursorValue: JSONValue?
        let fields: [String]
    }

    static let defaultCommentFields = ["id", "author_nickname", "text", "like_count", "created_at"]
    static let allowedCommentFields = ["id", "author_nickname", "text", "like_count", "reply_count", "pinned", "created_at"]
    private static let maxOpaqueCursorBytes = 4096

    static func helpValue(subcommand: String?) -> Value {
        let usage: String
        let description: String
        let options: [String]
        let examples: [String]

        switch subcommand {
        case "view":
            usage = "xyz-axi episode view <eid> [--full] [--format toon|json]"
            description = "Fetch episode detail from the Xiaoyuzhou account session with 1,000-character preview truncation by default"
            options = [
                "--full: disable 1,000-character truncation on description and shownotes",
                "--format toon|json: select output format",
            ]
            examples = [
                "xyz-axi episode view <eid>",
                "xyz-axi episode view <eid> --full --format json",
            ]
        case "comments":
            usage = "xyz-axi episode comments <eid> [--limit N] [--cursor <token>] [--order hot|time|timestamp] [--fields ...] [--format toon|json]"
            description = "Read primary comments for an episode with cursor pagination (read-only)"
            options = [
                "--limit N: maximum rows per page (default 20, range 1-100)",
                "--cursor <token>: opaque next_cursor token from a previous page",
                "--order hot|time|timestamp: comment sort order (default hot)",
                "--fields ...: comma-separated subset of id,author_nickname,text,like_count,reply_count,pinned,created_at",
                "--format toon|json: select output format",
            ]
            examples = [
                "xyz-axi episode comments <eid>",
                "xyz-axi episode comments <eid> --limit 10 --order time --format json",
            ]
        default:
            usage = "xyz-axi episode <view|comments> <eid> [options]"
            description = "Inspect episode details and read-only primary comments using the authenticated Xiaoyuzhou account session"
            options = [
                "view <eid> [--full]: fetch episode detail and sanitized shownotes/description",
                "comments <eid> [--limit N] [--cursor <token>] [--order hot|time|timestamp] [--fields ...]: paginate primary comments",
                "--format toon|json: select output format",
            ]
            examples = [
                "xyz-axi episode view --help",
                "xyz-axi episode comments --help",
            ]
        }

        return .object([
            ("usage", .string(usage)),
            ("description", .string(description)),
            ("options", .array(options.map(Value.string))),
            ("examples", .array(examples.map(Value.string))),
        ])
    }

    static func parseView(_ args: [String]) throws -> ViewRequest {
        guard args.count >= 2, args[0] == "episode", args[1] == "view" else {
            throw Failure.invalid("Unknown episode subcommand")
        }
        var full = false
        var eid: String?
        var i = 2
        while i < args.count {
            let arg = args[i]
            if arg == "--full" {
                guard !full else { throw Failure.invalid("Specify --full only once") }
                full = true
                i += 1
                continue
            }
            if arg.hasPrefix("-") {
                throw Failure.invalid("Unknown option \(arg)")
            }
            guard eid == nil else { throw Failure.invalid("Unexpected extra argument") }
            eid = arg
            i += 1
        }
        guard let eid, XYZAXINetworkPolicy.isValidResourceID(eid) else {
            throw Failure.invalid("Valid episode <eid> is required")
        }
        return ViewRequest(eid: eid, full: full)
    }

    static func parseComments(_ args: [String]) throws -> CommentsRequest {
        guard args.count >= 2, args[0] == "episode", args[1] == "comments" else {
            throw Failure.invalid("Unknown episode subcommand")
        }
        var flags: [String: String] = [:]
        var eid: String?
        var i = 2
        while i < args.count {
            let arg = args[i]
            if arg.hasPrefix("--") {
                guard ["--limit", "--cursor", "--order", "--fields"].contains(arg),
                      flags[arg] == nil,
                      i + 1 < args.count,
                      !args[i + 1].isEmpty,
                      !args[i + 1].hasPrefix("--") else {
                    throw Failure.invalid("Invalid option or missing value")
                }
                flags[arg] = args[i + 1]
                i += 2
                continue
            }
            if arg.hasPrefix("-") {
                throw Failure.invalid("Unknown option \(arg)")
            }
            guard eid == nil else { throw Failure.invalid("Unexpected extra argument") }
            eid = arg
            i += 1
        }
        guard let eid, XYZAXINetworkPolicy.isValidResourceID(eid) else {
            throw Failure.invalid("Valid episode <eid> is required")
        }

        let limit: Int
        if let rawLimit = flags["--limit"] {
            guard let parsed = Int(rawLimit), (1...100).contains(parsed) else {
                throw Failure.invalid("--limit requires 1 to 100")
            }
            limit = parsed
        } else {
            limit = 20
        }

        let order: CommentOrder
        if let rawOrder = flags["--order"] {
            guard let parsed = CommentOrder(rawValue: rawOrder.lowercased()) else {
                throw Failure.invalid("--order requires hot, time, or timestamp")
            }
            order = parsed
        } else {
            order = .hot
        }

        let cursorValue: JSONValue?
        if let rawCursor = flags["--cursor"] {
            cursorValue = try decodeOpaqueCursor(rawCursor)
        } else {
            cursorValue = nil
        }

        let fields: [String]
        if let rawFields = flags["--fields"] {
            let parsed = rawFields.components(separatedBy: ",")
            guard !parsed.isEmpty,
                  Set(parsed).count == parsed.count,
                  parsed.allSatisfy(allowedCommentFields.contains) else {
                throw Failure.invalid("Invalid --fields")
            }
            fields = parsed
        } else {
            fields = defaultCommentFields
        }

        return CommentsRequest(
            eid: eid,
            limit: limit,
            order: order,
            cursorValue: cursorValue,
            fields: fields
        )
    }

    static func run(
        remaining: [String],
        format: Format,
        dependencies: AuthServiceDependencies
    ) async -> Result {
        func validationError(_ message: String) -> Result {
            let value: Value = .object([
                ("error", .string(message)),
                ("code", .string("VALIDATION_ERROR")),
                ("help", .array([.string("Run `xyz-axi episode --help`")])),
            ])
            return Result(output: Renderer.render(value, format: format), exitCode: 2)
        }

        func failure(_ code: String, _ message: String) -> Result {
            let value: Value = .object([
                ("error", .string(message)),
                ("code", .string(code)),
                ("help", .array([.string("Run `xyz-axi episode --help`")])),
            ])
            return Result(output: Renderer.render(value, format: format), exitCode: 1)
        }

        let args = Array(remaining.dropFirst())
        if args.contains("--help") || args.contains("-h") {
            let validHelp = args == ["--help"] || args == ["-h"]
                || (args.count == 2 && ["view", "comments"].contains(args[0]) && (args[1] == "--help" || args[1] == "-h"))
            guard validHelp else {
                return validationError("Invalid help arguments")
            }
            let sub = args.count == 2 ? args[0] : nil
            return Result(output: Renderer.render(helpValue(subcommand: sub), format: format), exitCode: 0)
        }

        guard let subcommand = args.first else {
            return validationError("Missing episode subcommand")
        }

        switch subcommand {
        case "view":
            let request: ViewRequest
            do {
                request = try parseView(remaining)
            } catch Failure.invalid(let message) {
                return validationError(message)
            } catch {
                return validationError("Invalid episode view arguments")
            }

            let client: XYZAXIAccountClient
            do {
                client = try AuthCommands.makeAccountClient(dependencies: dependencies)
            } catch let err as ExporterError {
                if case .invalidArguments(let msg) = err {
                    return validationError(msg)
                }
                return failure(err.code.uppercased(), err.description)
            } catch {
                return failure("CREDENTIAL_UNREADABLE", "Failed to initialize Keychain session store")
            }

            do {
                let (json, _) = try await client.performAuthenticatedRequest(
                    operation: .episodeGet,
                    queryItems: [URLQueryItem(name: "eid", value: request.eid)]
                )
                let rendered = try EpisodeDetail.render(requestedID: request.eid, root: json, full: request.full)
                return Result(output: Renderer.render(rendered, format: format), exitCode: 0)
            } catch let err as ExporterError {
                return failure(err.code.uppercased(), err.description)
            } catch EpisodeDetail.Failure.mismatchedID {
                return failure("EPISODE_ID_MISMATCH", "Episode detail response eid did not match requested eid")
            } catch EpisodeDetail.Failure.missingID, EpisodeDetail.Failure.invalidResponse {
                return failure("INVALID_RESPONSE_SHAPE", "episode.get returned an unexpected response shape")
            } catch EpisodeDetail.Failure.invalidRequestID {
                return validationError("Valid episode <eid> is required")
            } catch {
                return failure("EPISODE_FETCH_FAILED", "Failed to fetch episode detail")
            }

        case "comments":
            let request: CommentsRequest
            do {
                request = try parseComments(remaining)
            } catch Failure.invalid(let message) {
                return validationError(message)
            } catch {
                return validationError("Invalid episode comments arguments")
            }

            let client: XYZAXIAccountClient
            do {
                client = try AuthCommands.makeAccountClient(dependencies: dependencies)
            } catch let err as ExporterError {
                if case .invalidArguments(let msg) = err {
                    return validationError(msg)
                }
                return failure(err.code.uppercased(), err.description)
            } catch {
                return failure("CREDENTIAL_UNREADABLE", "Failed to initialize Keychain session store")
            }

            var payload: [String: JSONValue] = [
                "owner": .object([
                    "id": .string(request.eid),
                    "type": .string("EPISODE"),
                ]),
                "order": .string(request.order.apiValue),
                "limit": .integer(request.limit),
            ]
            if let cursorValue = request.cursorValue {
                payload["loadMoreKey"] = cursorValue
            }

            do {
                let (json, _) = try await client.performAuthenticatedRequest(
                    operation: .commentPrimaryList,
                    payload: payload
                )
                let value = try renderCommentsResponse(json, request: request)
                return Result(output: Renderer.render(value, format: format), exitCode: 0)
            } catch let err as ExporterError {
                return failure(err.code.uppercased(), err.description)
            } catch {
                return failure("COMMENTS_FETCH_FAILED", "Failed to fetch episode comments")
            }

        default:
            return validationError("Unknown episode subcommand")
        }
    }

    static func renderCommentsResponse(_ root: JSONValue, request: CommentsRequest) throws -> Value {
        let op = XYZAXIOperation.commentPrimaryList.rawValue
        let page = try ResponseParsers.parsePaginatedEnvelope(root, source: op)

        let totalCount = try extractTotalCount(from: root, source: op)
        let nextCursor = try encodeOpaqueCursor(
            page.rawCursor,
            inputCursor: request.cursorValue,
            source: op
        )

        let truncated = page.entries.count > request.limit
        let selectedEntries = Array(page.entries.prefix(request.limit))
        let rows = try selectedEntries.map { entry in
            try parseCommentRow(entry, fields: request.fields, source: op)
        }

        var fields: [(String, Value)] = [
            ("eid", .string(request.eid)),
            ("order", .string(request.order.rawValue)),
            ("returned", .integer(rows.count)),
            ("total_count", totalCount.map(Value.integer) ?? .null),
            ("truncated", .bool(truncated)),
            ("has_more", .bool(nextCursor != nil)),
            ("next_cursor", nextCursor.map(Value.string) ?? .null),
            ("comments", .array(rows)),
        ]
        if nextCursor != nil {
            let orderFlag = request.order == .hot ? "" : " --order \(request.order.rawValue)"
            fields.append(("help", .array([.string("Run `xyz-axi episode comments \(request.eid)\(orderFlag) --cursor <next_cursor>`")])))
        }
        return .object(fields)
    }

    private static func extractTotalCount(from root: JSONValue, source: String) throws -> Int? {
        guard let obj = root.objectValue else {
            throw ExporterError.invalidResponseShape(operation: source)
        }
        let topField = FieldReader.nonNegativeInt("totalCount", in: obj)
        guard topField.valid else {
            throw ExporterError.invalidResponseShape(operation: source)
        }
        if topField.state != .missing {
            return topField.value
        }
        if let nested = obj["data"]?.objectValue {
            let nestedField = FieldReader.nonNegativeInt("totalCount", in: nested)
            guard nestedField.valid else {
                throw ExporterError.invalidResponseShape(operation: source)
            }
            return nestedField.value
        }
        return nil
    }

    private static func parseCommentRow(
        _ entry: JSONValue,
        fields: [String],
        source: String
    ) throws -> Value {
        guard let obj = entry.objectValue else {
            throw ExporterError.invalidResponseShape(operation: source)
        }
        let idField = FieldReader.string("id", in: obj)
        guard idField.valid,
              let rawID = idField.value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawID.isEmpty else {
            throw ExporterError.invalidResponseShape(operation: source)
        }
        let textField = FieldReader.string("text", in: obj)
        let likeField = FieldReader.nonNegativeInt("likeCount", in: obj)
        let replyField = FieldReader.nonNegativeInt("threadReplyCount", in: obj)
        let pinnedField = FieldReader.boolean("pinned", in: obj)
        let createdAtField = FieldReader.string("createdAt", in: obj)
        guard textField.valid,
              likeField.valid,
              replyField.valid,
              pinnedField.valid,
              createdAtField.valid else {
            throw ExporterError.invalidResponseShape(operation: source)
        }

        let authorNickname: String?
        if let rawAuthor = obj["author"], rawAuthor != .null {
            guard let authorObj = rawAuthor.objectValue else {
                throw ExporterError.invalidResponseShape(operation: source)
            }
            let nickField = FieldReader.string("nickname", in: authorObj)
            guard nickField.valid else {
                throw ExporterError.invalidResponseShape(operation: source)
            }
            authorNickname = nickField.value.map {
                TextSanitizer.sanitizePlainText($0).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        } else {
            authorNickname = nil
        }

        let cleanText = textField.value.map { TextSanitizer.sanitizePlainText($0) }
        let cleanCreatedAt = createdAtField.value.map {
            TextSanitizer.sanitizePlainText($0).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let values: [String: Value] = [
            "id": .string(TextSanitizer.sanitizePlainText(rawID)),
            "author_nickname": authorNickname.map(Value.string) ?? .null,
            "text": cleanText.map(Value.string) ?? .null,
            "like_count": likeField.value.map(Value.integer) ?? .null,
            "reply_count": replyField.value.map(Value.integer) ?? .null,
            "pinned": pinnedField.value.map(Value.bool) ?? .null,
            "created_at": cleanCreatedAt.map(Value.string) ?? .null,
        ]
        return .object(fields.map { ($0, values[$0]!) })
    }

    static func encodeOpaqueCursor(
        _ rawCursor: JSONValue?,
        inputCursor: JSONValue?,
        source: String
    ) throws -> String? {
        guard let rawCursor else { return nil }
        switch rawCursor {
        case .null:
            return nil
        case .string(let s):
            if s.isEmpty { return nil }
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                throw ExporterError.cursorAnomaly(source: source, reason: "blank_string_cursor")
            }
            let normalized: JSONValue = .string(trimmed)
            if let inputCursor, normalized == inputCursor {
                throw ExporterError.cursorAnomaly(source: source, reason: "cursor_loop")
            }
            return try encodeJSONToBase64URL(normalized)
        case .object(let dict):
            guard !dict.isEmpty else { return nil }
            if let inputCursor, rawCursor == inputCursor {
                throw ExporterError.cursorAnomaly(source: source, reason: "cursor_loop")
            }
            return try encodeJSONToBase64URL(rawCursor)
        default:
            throw ExporterError.cursorAnomaly(source: source, reason: "unexpected_cursor_type")
        }
    }

    private static func encodeJSONToBase64URL(_ value: JSONValue) throws -> String {
        let obj = foundationObject(from: value)
        let data = try JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys, .fragmentsAllowed])
        return data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func decodeOpaqueCursor(_ token: String) throws -> JSONValue {
        guard !token.isEmpty, token.utf8.count <= maxOpaqueCursorBytes else {
            throw Failure.invalid("Invalid --cursor")
        }
        var base64 = token
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder != 0 {
            base64 += String(repeating: "=", count: 4 - remainder)
        }
        guard let data = Data(base64Encoded: base64),
              data.count <= maxOpaqueCursorBytes,
              let parsed = try? JSONValue.parse(data: data) else {
            throw Failure.invalid("Invalid --cursor")
        }
        switch parsed {
        case .object(let dict) where !dict.isEmpty:
            return parsed
        case .string(let s) where !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty:
            return parsed
        default:
            throw Failure.invalid("Invalid --cursor")
        }
    }

    static func foundationObject(from value: JSONValue) -> Any {
        switch value {
        case .object(let dict):
            return dict.mapValues { foundationObject(from: $0) }
        case .array(let arr):
            return arr.map { foundationObject(from: $0) }
        case .string(let s):
            return s
        case .integer(let i):
            return i
        case .number(let d):
            return d
        case .bool(let b):
            return b
        case .null:
            return NSNull()
        }
    }
}
