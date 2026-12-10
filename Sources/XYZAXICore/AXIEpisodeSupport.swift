import Foundation
import XiaoyuzhouExporterCore

extension JSONValue {
    /// Converts `JSONValue` back into Foundation JSON primitives for `JSONSerialization`.
    func toFoundationObject() -> Any {
        switch self {
        case .null:
            return NSNull()
        case .bool(let b):
            return b
        case .integer(let i):
            return i
        case .number(let d):
            return d
        case .string(let s):
            return s
        case .array(let arr):
            return arr.map { $0.toFoundationObject() }
        case .object(let dict):
            var out: [String: Any] = [:]
            out.reserveCapacity(dict.count)
            for (k, v) in dict {
                out[k] = v.toFoundationObject()
            }
            return out
        }
    }
}

/// Encodes and decodes opaque pagination cursors (`cur1:<base64url(canonical JSON)>`)
/// so `loadMoreKey` objects, strings, and numbers round-trip safely on the CLI.
enum CursorCodec {
    private static let prefix = "cur1:"

    static func normalizedCursor(_ rawCursor: JSONValue?) -> JSONValue? {
        guard let rawCursor else { return nil }
        switch rawCursor {
        case .null:
            return nil
        case .string(let s) where s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty:
            return nil
        default:
            return rawCursor
        }
    }

    static func encode(_ rawCursor: JSONValue?) -> String? {
        guard let rawCursor = normalizedCursor(rawCursor) else {
            return nil
        }
        let foundation = rawCursor.toFoundationObject()
        let data: Data?
        if JSONSerialization.isValidJSONObject(foundation) {
            data = try? JSONSerialization.data(
                withJSONObject: foundation,
                options: [.sortedKeys, .withoutEscapingSlashes]
            )
        } else {
            data = try? JSONSerialization.data(
                withJSONObject: foundation,
                options: [.sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed]
            )
        }
        guard let data else { return nil }
        let base64 = data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return prefix + base64
    }

    static func decode(_ token: String) throws -> JSONValue {
        guard token.hasPrefix(prefix) else {
            throw ExporterError.invalidArguments("Invalid --cursor token")
        }
        let encoded = String(token.dropFirst(prefix.count))
        guard !encoded.isEmpty else {
            throw ExporterError.invalidArguments("Invalid --cursor token")
        }
        var base64 = encoded
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder != 0 {
            base64 += String(repeating: "=", count: 4 - remainder)
        }
        guard let data = Data(base64Encoded: base64),
              let parsed = try? JSONValue.parse(data: data),
              let normalized = normalizedCursor(parsed)
        else {
            throw ExporterError.invalidArguments("Invalid --cursor token")
        }
        return normalized
    }
}

struct AXIEpisodeSummary: Equatable, Sendable {
    let eid: String?
    let pid: String?
    let title: String?
    let podcastTitle: String?
    let pubDate: String?
    let durationSeconds: Int?
    let description: String?
    let descriptionTruncated: Bool

    init(
        eid: String?,
        pid: String?,
        title: String?,
        podcastTitle: String?,
        pubDate: String?,
        durationSeconds: Int?,
        description: String?,
        descriptionTruncated: Bool = false
    ) {
        self.eid = eid
        self.pid = pid
        self.title = title
        self.podcastTitle = podcastTitle
        self.pubDate = pubDate
        self.durationSeconds = durationSeconds
        self.description = description
        self.descriptionTruncated = descriptionTruncated
    }
}

enum AXIEpisodeFields {
    static let maxDescriptionLength = 1000
    static let defaultFields = ["eid", "title", "podcast_title", "pub_date"]
    static let inboxAllowed = ["eid", "title", "podcast_title", "pub_date", "duration_seconds", "pid", "description"]
    static let recommendationsAllowed = inboxAllowed + ["rank"]

    static func parseFields(_ raw: String?, allowed: [String]) throws -> [String] {
        guard let raw else {
            return defaultFields
        }
        let fields = raw.components(separatedBy: ",")
        guard !fields.isEmpty,
              fields.allSatisfy({ !$0.isEmpty && allowed.contains($0) }),
              Set(fields).count == fields.count
        else {
            throw ExporterError.invalidArguments("Invalid --fields")
        }
        return fields
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty
        else {
            return nil
        }
        return value
    }

    static func parseEpisodeObject(_ obj: [String: JSONValue], operation: String) throws -> AXIEpisodeSummary {
        try extractEpisodeSummary(from: obj, operation: operation, strict: true)
    }

    static func extractLenientEpisodeSummary(from obj: [String: JSONValue]) -> AXIEpisodeSummary {
        (try? extractEpisodeSummary(from: obj, operation: "episode", strict: false))
            ?? AXIEpisodeSummary(
                eid: nil,
                pid: nil,
                title: nil,
                podcastTitle: nil,
                pubDate: nil,
                durationSeconds: nil,
                description: nil,
                descriptionTruncated: false
            )
    }

    private static func extractEpisodeSummary(
        from obj: [String: JSONValue],
        operation: String,
        strict: Bool
    ) throws -> AXIEpisodeSummary {
        let eidField = FieldReader.string("eid", in: obj)
        let titleField = FieldReader.string("title", in: obj)
        let pubDateField = FieldReader.string("pubDate", in: obj)
        let durationField = FieldReader.nonNegativeInt("duration", in: obj)
        let descriptionField = FieldReader.string("description", in: obj)

        let directPid = FieldReader.string("pid", in: obj)
        let podcastRaw = obj["podcast"]
        let podcastObj: [String: JSONValue]?
        if let podcastRaw {
            if case .null = podcastRaw {
                podcastObj = nil
            } else if case .object(let dict) = podcastRaw {
                podcastObj = dict
            } else if strict {
                throw ExporterError.invalidResponseShape(operation: operation)
            } else {
                podcastObj = nil
            }
        } else {
            podcastObj = nil
        }

        let nestedPid = podcastObj.map { FieldReader.string("pid", in: $0) }
        let podcastTitleField: (value: String?, state: FieldState, valid: Bool) =
            podcastObj.map { FieldReader.string("title", in: $0) } ?? (nil, .missing, true)

        if strict {
            guard eidField.valid,
                  directPid.valid,
                  nestedPid?.valid ?? true,
                  titleField.valid,
                  podcastTitleField.valid,
                  pubDateField.valid,
                  durationField.valid,
                  descriptionField.valid
            else {
                throw ExporterError.invalidResponseShape(operation: operation)
            }
            if let dPid = nonEmpty(directPid.value),
               let nPid = nonEmpty(nestedPid?.value),
               dPid != nPid
            {
                throw ExporterError.invalidResponseShape(operation: operation)
            }
        }

        let resolvedPid = nonEmpty(directPid.value) ?? nonEmpty(nestedPid?.value)
        let rawDescription = descriptionField.value
        let truncated = (rawDescription?.count ?? 0) > maxDescriptionLength
        let previewDescription = rawDescription.map { String($0.prefix(maxDescriptionLength)) }

        return AXIEpisodeSummary(
            eid: eidField.value,
            pid: resolvedPid,
            title: titleField.value,
            podcastTitle: podcastTitleField.value,
            pubDate: pubDateField.value,
            durationSeconds: durationField.value,
            description: previewDescription,
            descriptionTruncated: truncated
        )
    }

    static func hasTruncatedDescription(fields: [String], summaries: [AXIEpisodeSummary]) -> Bool {
        fields.contains("description") && summaries.contains(where: \.descriptionTruncated)
    }

    static func renderRow(fields: [String], episode: AXIEpisodeSummary, rank: Int? = nil) -> Value {
        let values: [String: Value] = [
            "eid": episode.eid.map(Value.string) ?? .null,
            "pid": episode.pid.map(Value.string) ?? .null,
            "title": episode.title.map(Value.string) ?? .null,
            "podcast_title": episode.podcastTitle.map(Value.string) ?? .null,
            "pub_date": episode.pubDate.map(Value.string) ?? .null,
            "duration_seconds": episode.durationSeconds.map(Value.integer) ?? .null,
            "description": episode.description.map(Value.string) ?? .null,
            "rank": rank.map(Value.integer) ?? .null,
        ]
        return .object(fields.map { ($0, values[$0] ?? .null) })
    }
}

enum AXICommandRunner {
    static func handleHelp(
        remaining: [String],
        validSubcommands: [String],
        commandHelp: String,
        format: Format,
        helpValue: (String?) -> Value
    ) -> Result? {
        let subArgs = Array(remaining.dropFirst())
        guard subArgs.contains("--help") || subArgs.contains("-h") else {
            return nil
        }
        let validHelp = subArgs == ["--help"] || subArgs == ["-h"]
            || (subArgs.count == 2 && validSubcommands.contains(subArgs[0]) && (subArgs[1] == "--help" || subArgs[1] == "-h"))
        guard validHelp else {
            return validationError("Invalid help arguments", commandHelp: commandHelp, format: format)
        }
        let sub = subArgs.count == 2 ? subArgs[0] : nil
        return Result(output: Renderer.render(helpValue(sub), format: format), exitCode: 0)
    }

    static func validationError(_ message: String, commandHelp: String, format: Format) -> Result {
        let value: Value = .object([
            ("error", .string(message)),
            ("code", .string("VALIDATION_ERROR")),
            ("help", .array([.string("Run `\(commandHelp)`")])),
        ])
        return Result(output: Renderer.render(value, format: format), exitCode: 2)
    }

    static func failureResult(_ error: ExporterError, commandHelp: String, format: Format) -> Result {
        let helpCommand: String
        switch error {
        case .notLoggedIn, .authExpired, .refreshFailed, .forbidden:
            helpCommand = "Run `xyz-axi auth login` in a local interactive terminal"
        default:
            helpCommand = "Run `\(commandHelp)`"
        }
        let value: Value = .object([
            ("error", .string(error.description)),
            ("code", .string(error.code.uppercased())),
            ("help", .array([.string(helpCommand)])),
        ])
        return Result(output: Renderer.render(value, format: format), exitCode: 1)
    }

    static func withAuthenticatedClient(
        dependencies: AuthServiceDependencies,
        commandHelp: String,
        format: Format,
        operation: (XYZAXIAccountClient) async throws -> Result
    ) async -> Result {
        let coordinator: KeychainSessionCoordinator
        do {
            coordinator = try AuthCommands.makeCoordinator(dependencies: dependencies)
        } catch let err as ExporterError {
            if case .invalidArguments(let message) = err {
                return validationError(message, commandHelp: commandHelp, format: format)
            }
            return failureResult(err, commandHelp: commandHelp, format: format)
        } catch {
            return failureResult(.credentialUnreadable(reason: "snapshot_failed", status: nil), commandHelp: commandHelp, format: format)
        }

        let client = XYZAXIAccountClient(
            transport: dependencies.transport,
            coordinator: coordinator,
            clock: dependencies.clock
        )
        do {
            return try await operation(client)
        } catch let err as ExporterError {
            if case .invalidArguments(let message) = err {
                return validationError(message, commandHelp: commandHelp, format: format)
            }
            return failureResult(err, commandHelp: commandHelp, format: format)
        } catch {
            return failureResult(.transportFailure(operation: "cli", detail: "unexpected_error"), commandHelp: commandHelp, format: format)
        }
    }
}
