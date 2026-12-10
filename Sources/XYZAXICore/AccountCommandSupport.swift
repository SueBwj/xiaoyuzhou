import Foundation
import XiaoyuzhouExporterCore

enum AccountCommandSupport {
    static let maxProgressBatchSize = 20

    enum Failure: Error {
        case invalid(String)
    }

    static func makeAccountClient(
        dependencies: AuthServiceDependencies
    ) throws -> (coordinator: KeychainSessionCoordinator, client: XYZAXIAccountClient) {
        let coordinator = try AuthCommands.makeCoordinator(dependencies: dependencies)
        let client = XYZAXIAccountClient(
            transport: dependencies.transport,
            coordinator: coordinator,
            clock: dependencies.clock
        )
        return (coordinator, client)
    }

    static func validationError(
        _ message: String,
        helpCommand: String,
        format: Format
    ) -> Result {
        let value: Value = .object([
            ("error", .string(message)),
            ("code", .string("VALIDATION_ERROR")),
            ("help", .array([.string("Run `\(helpCommand)`")])),
        ])
        return Result(output: Renderer.render(value, format: format), exitCode: 2)
    }

    static func errorResult(
        _ error: Error,
        helpCommand: String,
        format: Format,
        includeAuthenticated: Bool = false
    ) -> Result {
        if case Failure.invalid(let message) = error {
            return validationError(message, helpCommand: helpCommand, format: format)
        }
        if let err = error as? ExporterError {
            if case .invalidArguments(let msg) = err {
                return validationError(msg, helpCommand: helpCommand, format: format)
            }
            var pairs: [(String, Value)] = []
            if includeAuthenticated {
                let authState: Value = AuthCommands.isConfirmedUnauthenticated(err) ? .bool(false) : .null
                pairs.append(("authenticated", authState))
            }
            pairs.append(("error", .string(err.description)))
            pairs.append(("code", .string(err.code.uppercased())))
            pairs.append(("help", .array([.string("Run `\(helpCommand)`")])))
            return Result(output: Renderer.render(.object(pairs), format: format), exitCode: 1)
        }
        var pairs: [(String, Value)] = []
        if includeAuthenticated {
            pairs.append(("authenticated", .null))
        }
        pairs.append(("error", .string("Operation failed")))
        pairs.append(("code", .string("OPERATION_FAILED")))
        pairs.append(("help", .array([.string("Run `\(helpCommand)`")])))
        return Result(output: Renderer.render(.object(pairs), format: format), exitCode: 1)
    }

    static func parseFields(
        _ raw: String?,
        defaultFields: [String],
        allowedFields: [String]
    ) throws -> [String] {
        guard let raw else {
            return defaultFields
        }
        let fields = raw.components(separatedBy: ",")
        guard !fields.isEmpty,
              fields.allSatisfy({ !$0.isEmpty }),
              Set(fields).count == fields.count,
              fields.allSatisfy(allowedFields.contains)
        else {
            throw Failure.invalid("Invalid --fields")
        }
        return fields
    }

    static func parseBoundedInt(
        _ raw: String,
        flag: String,
        range: ClosedRange<Int>
    ) throws -> Int {
        guard let value = Int(raw), range.contains(value) else {
            throw Failure.invalid("\(flag) requires \(range.lowerBound) to \(range.upperBound)")
        }
        return value
    }

    static func parseNonNegativeStrictInt(
        _ raw: String,
        flag: String
    ) throws -> Int {
        guard !raw.isEmpty,
              raw.unicodeScalars.allSatisfy({ $0.value >= 48 && $0.value <= 57 }),
              let value = Int(raw),
              value >= 0
        else {
            throw Failure.invalid("\(flag) requires a non-negative integer")
        }
        return value
    }

    static func validateEpisodeID(_ raw: String) throws -> String {
        guard !raw.isEmpty,
              raw.count <= 128,
              let first = raw.unicodeScalars.first,
              (first.value >= 48 && first.value <= 57)
                || (first.value >= 65 && first.value <= 90)
                || (first.value >= 97 && first.value <= 122),
              raw.unicodeScalars.allSatisfy({ scalar in
                  (scalar.value >= 48 && scalar.value <= 57)
                      || (scalar.value >= 65 && scalar.value <= 90)
                      || (scalar.value >= 97 && scalar.value <= 122)
                      || scalar.value == 95
                      || scalar.value == 45
              })
        else {
            throw Failure.invalid("Invalid episode id")
        }
        return raw
    }

    static func trimmedNonEmpty(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty
        else {
            return nil
        }
        return trimmed
    }

    static func sanitizeInlineText(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let scalars = raw.unicodeScalars.map { scalar -> UnicodeScalar in
            if CharacterSet.controlCharacters.contains(scalar) {
                return UnicodeScalar(32)!
            }
            return scalar
        }
        let collapsed = String(String.UnicodeScalarView(scalars))
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
        return collapsed.isEmpty ? nil : collapsed
    }

    static func formatHoursMinutes(_ totalSeconds: Int) -> String {
        let clamped = max(0, totalSeconds)
        let hours = clamped / 3600
        let minutes = (clamped % 3600) / 60
        return "\(hours)h \(minutes)m"
    }

    enum ProgressNumber: Sendable, Equatable {
        case integer(Int)
        case decimal(Double)

        var asValue: Value {
            switch self {
            case .integer(let i): return .integer(i)
            case .decimal(let d): return .number(d)
            }
        }

        var flooredInt: Int? {
            switch self {
            case .integer(let i): return i
            case .decimal(let d):
                guard d.isFinite, d >= 0 else { return nil }
                let floored = floor(d)
                guard floored < Double(Int.max) else { return nil }
                return Int(floored)
            }
        }
    }

    struct ResolvedProgress: Sendable {
        let eid: String
        let status: String
        let seconds: ProgressNumber?
        let playedAt: String?

        var value: Value {
            seconds?.asValue ?? .null
        }
    }

    struct ProgressBatchSummary: Sendable {
        let byEpisodeID: [String: ResolvedProgress]
        let coverage: String
    }

    /// Fetches playback progress in batches of at most 20 episodes, preserving strict
    /// distinction between real zero, missing keys, explicit null, not-returned IDs,
    /// failed batch requests, and anomalies.
    static func fetchPlaybackProgress(
        client: XYZAXIAccountClient,
        episodes: [(eid: String?, pid: String?)]
    ) async throws -> ProgressBatchSummary {
        var uniqueEpisodes: [(eid: String, expectedPid: String?)] = []
        var expectedPidByEid: [String: String?] = [:]
        var conflictingEids: Set<String> = []

        for item in episodes {
            guard let rawEid = item.eid?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawEid.isEmpty
            else {
                continue
            }
            if let existing = expectedPidByEid[rawEid] {
                if let ePid = existing, let rowPid = item.pid, ePid != rowPid {
                    conflictingEids.insert(rawEid)
                }
            } else {
                expectedPidByEid[rawEid] = item.pid
                uniqueEpisodes.append((rawEid, item.pid))
            }
        }

        var resolved: [String: ResolvedProgress] = [:]
        var hasPartialOrAnomaly = !conflictingEids.isEmpty
        for eid in conflictingEids {
            resolved[eid] = ResolvedProgress(
                eid: eid,
                status: "rejected_anomaly",
                seconds: nil,
                playedAt: nil
            )
        }

        let queryable = uniqueEpisodes.filter { !conflictingEids.contains($0.eid) }
        guard !queryable.isEmpty else {
            return ProgressBatchSummary(
                byEpisodeID: resolved,
                coverage: hasPartialOrAnomaly ? "partial" : "complete"
            )
        }

        var seenAcrossBatches: Set<String> = []
        var offset = 0
        while offset < queryable.count {
            let end = min(offset + maxProgressBatchSize, queryable.count)
            let batch = Array(queryable[offset..<end])
            offset = end

            let root: JSONValue
            do {
                (root, _) = try await client.performAuthenticatedRequest(
                    operation: .playbackProgressList,
                    payload: ["eids": .array(batch.map { .string($0.eid) })]
                )
            } catch let err as ExporterError {
                if XYZAXIAccountClient.isTerminalAuthError(err) {
                    throw err
                }
                hasPartialOrAnomaly = true
                for item in batch {
                    resolved[item.eid] = ResolvedProgress(
                        eid: item.eid,
                        status: "unverified_request_failed",
                        seconds: nil,
                        playedAt: nil
                    )
                }
                continue
            }

            guard let rowsArray = extractArrayEnvelope(root) else {
                hasPartialOrAnomaly = true
                for item in batch {
                    resolved[item.eid] = ResolvedProgress(
                        eid: item.eid,
                        status: "unverified_request_failed",
                        seconds: nil,
                        playedAt: nil
                    )
                }
                continue
            }

            let expectedInBatch = Dictionary(uniqueKeysWithValues: batch.map { ($0.eid, $0.expectedPid) })
            let requestedSet = Set(batch.map(\.eid))
            var batchResolved: [String: ResolvedProgress] = [:]

            for rowValue in rowsArray {
                guard let row = rowValue.objectValue,
                      let rawEid = row["eid"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !rawEid.isEmpty
                else {
                    hasPartialOrAnomaly = true
                    continue
                }
                guard requestedSet.contains(rawEid) else {
                    hasPartialOrAnomaly = true
                    continue
                }
                if seenAcrossBatches.contains(rawEid) || batchResolved[rawEid] != nil {
                    hasPartialOrAnomaly = true
                    continue
                }

                let pidField = FieldReader.string("pid", in: row)
                let expectedPid = expectedInBatch[rawEid] ?? nil
                if !pidField.valid || pidField.value == nil || (expectedPid != nil && pidField.value != expectedPid) {
                    hasPartialOrAnomaly = true
                    seenAcrossBatches.insert(rawEid)
                    batchResolved[rawEid] = ResolvedProgress(
                        eid: rawEid,
                        status: "rejected_anomaly",
                        seconds: nil,
                        playedAt: nil
                    )
                    continue
                }

                let playedAtField = FieldReader.string("playedAt", in: row)
                guard playedAtField.valid else {
                    hasPartialOrAnomaly = true
                    seenAcrossBatches.insert(rawEid)
                    batchResolved[rawEid] = ResolvedProgress(
                        eid: rawEid,
                        status: "rejected_anomaly",
                        seconds: nil,
                        playedAt: nil
                    )
                    continue
                }

                let parsedProgress = parseNonNegativeProgress(row["progress"])
                if parsedProgress.status == "rejected_anomaly" {
                    hasPartialOrAnomaly = true
                }
                seenAcrossBatches.insert(rawEid)
                batchResolved[rawEid] = ResolvedProgress(
                    eid: rawEid,
                    status: parsedProgress.status,
                    seconds: parsedProgress.number,
                    playedAt: sanitizeInlineText(playedAtField.value)
                )
            }

            for item in batch {
                if let entry = batchResolved[item.eid] {
                    resolved[item.eid] = entry
                } else {
                    seenAcrossBatches.insert(item.eid)
                    resolved[item.eid] = ResolvedProgress(
                        eid: item.eid,
                        status: "not_returned",
                        seconds: nil,
                        playedAt: nil
                    )
                }
            }
        }

        return ProgressBatchSummary(
            byEpisodeID: resolved,
            coverage: hasPartialOrAnomaly ? "partial" : "complete"
        )
    }

    private static func extractArrayEnvelope(_ root: JSONValue) -> [JSONValue]? {
        guard let obj = root.objectValue else { return nil }
        if let arr = obj["data"]?.arrayValue {
            return arr
        }
        if let nested = obj["data"]?.objectValue?["data"]?.arrayValue {
            return nested
        }
        return nil
    }

    private static func parseNonNegativeProgress(_ raw: JSONValue?) -> (status: String, number: ProgressNumber?) {
        guard let raw else {
            return ("missing", nil)
        }
        switch raw {
        case .null:
            return ("explicit_null", nil)
        case .integer(let i):
            guard i >= 0 else { return ("rejected_anomaly", nil) }
            return ("present", .integer(i))
        case .number(let d):
            guard d.isFinite, d >= 0 else { return ("rejected_anomaly", nil) }
            let floored = floor(d)
            guard floored < Double(Int.max) else { return ("rejected_anomaly", nil) }
            if floored == d {
                return ("present", .integer(Int(d)))
            }
            return ("present", .decimal(d))
        default:
            return ("rejected_anomaly", nil)
        }
    }

    static func parseStringCursor(_ raw: JSONValue?, operation: String) throws -> String? {
        guard let raw else { return nil }
        switch raw {
        case .null:
            return nil
        case .string(let s):
            if s.isEmpty { return nil }
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                throw ExporterError.cursorAnomaly(source: operation, reason: "blank_string_cursor")
            }
            return trimmed
        default:
            throw ExporterError.cursorAnomaly(source: operation, reason: "expected_string_cursor")
        }
    }

    struct EpisodeMetadata: Sendable {
        let eid: String
        let pid: String?
        let title: String?
        let podcastTitle: String?
        let durationSeconds: Int?
    }

    static func fetchSingleEpisode(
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
        guard directPid.valid, nestedPid?.valid ?? true else {
            throw ExporterError.invalidResponseShape(operation: XYZAXIOperation.episodeGet.rawValue)
        }
        let directPidValue = trimmedNonEmpty(directPid.value)
        let nestedPidValue = trimmedNonEmpty(nestedPid?.value)
        if directPid.state == .present && directPidValue == nil {
            throw ExporterError.invalidResponseShape(operation: XYZAXIOperation.episodeGet.rawValue)
        }
        if nestedPid?.state == .present && nestedPidValue == nil {
            throw ExporterError.invalidResponseShape(operation: XYZAXIOperation.episodeGet.rawValue)
        }
        let pid: String?
        if let d = directPidValue {
            if let n = nestedPidValue, d != n {
                throw ExporterError.invalidResponseShape(operation: XYZAXIOperation.episodeGet.rawValue)
            }
            pid = d
        } else {
            pid = nestedPidValue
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
            title: sanitizeInlineText(titleField.value),
            podcastTitle: sanitizeInlineText(podcastTitleField?.value),
            durationSeconds: durationField.state == .present ? durationField.value : nil
        )
    }
}
