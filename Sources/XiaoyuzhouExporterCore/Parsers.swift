import Foundation

public struct PaginatedPage: Sendable {
    public let entries: [JSONValue]
    public let rawCursor: JSONValue?
}

public enum CursorToken: Sendable, Equatable {
    case string(String)
    case skipObject(Int)

    public var canonicalKey: String {
        switch self {
        case .string(let s):
            return "str:\(s)"
        case .skipObject(let skip):
            return "skip:\(skip)"
        }
    }

    public var requestParameterValue: Any {
        switch self {
        case .string(let s):
            return s
        case .skipObject(let skip):
            return ["skip": skip]
        }
    }
}

public enum ResponseParsers {
    /// Parses both direct upstream envelope `{ data: [...], loadMoreKey: ... }`
    /// and wrapped envelope `{ data: { data: [...], loadMoreKey: ... } }` (without
    /// top-level loadMoreKey), matching pinned upstream/OpenCLI handling.
    public static func parsePaginatedEnvelope(_ root: JSONValue, source: String) throws -> PaginatedPage {
        guard let obj = root.objectValue, let payload = obj["data"] else {
            throw ExporterError.invalidResponseShape(operation: source)
        }
        if let arr = payload.arrayValue {
            return PaginatedPage(entries: arr, rawCursor: obj["loadMoreKey"])
        }
        if let nested = payload.objectValue,
           let arr = nested["data"]?.arrayValue,
           obj["loadMoreKey"] == nil
        {
            return PaginatedPage(entries: arr, rawCursor: nested["loadMoreKey"])
        }
        throw ExporterError.invalidResponseShape(operation: source)
    }

    public static func parseStringCursor(_ raw: JSONValue?, source: String) throws -> CursorToken? {
        guard let raw else { return nil }
        switch raw {
        case .null:
            return nil
        case .string(let s):
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if s.isEmpty {
                return nil
            }
            guard !trimmed.isEmpty else {
                throw ExporterError.cursorAnomaly(source: source, reason: "blank_string_cursor")
            }
            return .string(trimmed)
        default:
            throw ExporterError.cursorAnomaly(source: source, reason: "expected_string_cursor")
        }
    }

    /// Subscription pagination uses `{ "skip": <non-negative int> }` per pinned
    /// `ultrazg/xyz/handlers/subscription.go`. Rejects string or malformed cursors.
    public static func parseSubscriptionCursor(_ raw: JSONValue?, source: String) throws -> CursorToken? {
        guard let raw else { return nil }
        switch raw {
        case .null:
            return nil
        case .object(let dict):
            guard let skipVal = dict["skip"], let skip = skipVal.intValue, skip >= 0 else {
                throw ExporterError.cursorAnomaly(source: source, reason: "invalid_skip_object_cursor")
            }
            return .skipObject(skip)
        default:
            throw ExporterError.cursorAnomaly(source: source, reason: "expected_object_cursor")
        }
    }

    // MARK: - Domain Record Parsers

    public static func parseSubscription(_ entry: JSONValue, source: String) throws -> SubscriptionRecord {
        guard let obj = entry.objectValue else {
            throw ExporterError.invalidResponseShape(operation: source)
        }
        let pidField = FieldReader.string("pid", in: obj)
        let titleField = FieldReader.string("title", in: obj)
        let authorField = FieldReader.string("author", in: obj)
        let starField = FieldReader.boolean("subscriptionStar", in: obj)
        guard pidField.valid, titleField.valid, authorField.valid, starField.valid else {
            throw ExporterError.invalidResponseShape(operation: source)
        }
        return SubscriptionRecord(
            pid: pidField.value,
            title: titleField.value,
            author: authorField.value,
            starred: starField.state == .present ? starField.value : nil,
            fieldStates: SubscriptionFieldStates(
                pid: pidField.state,
                title: titleField.state,
                author: authorField.state,
                starred: starField.state
            )
        )
    }

    public static func parseFavoriteEpisode(_ entry: JSONValue, source: String) throws -> FavoriteEpisodeRecord {
        guard let obj = entry.objectValue else {
            throw ExporterError.invalidResponseShape(operation: source)
        }
        let eidField = FieldReader.string("eid", in: obj)
        var pidField = FieldReader.string("pid", in: obj)
        if pidField.state == .missing, let podcastObj = obj["podcast"]?.objectValue {
            pidField = FieldReader.string("pid", in: podcastObj)
        }
        let titleField = FieldReader.string("title", in: obj)
        guard eidField.valid, pidField.valid, titleField.valid else {
            throw ExporterError.invalidResponseShape(operation: source)
        }
        return FavoriteEpisodeRecord(
            eid: eidField.value,
            pid: pidField.value,
            title: titleField.value,
            fieldStates: FavoriteEpisodeFieldStates(
                eid: eidField.state,
                pid: pidField.state,
                title: titleField.state
            )
        )
    }

    /// Parses collected comment without reading or retaining comment author profile fields.
    public static func parseFavoriteComment(_ entry: JSONValue, source: String) throws -> FavoriteCommentRecord {
        guard let obj = entry.objectValue else {
            throw ExporterError.invalidResponseShape(operation: source)
        }
        let idField = FieldReader.string("id", in: obj)
        let collectedAtField = FieldReader.string("collectedAt", in: obj)
        let textField = FieldReader.string("text", in: obj)

        let eidField: (value: String?, state: FieldState, valid: Bool)
        if let episodeObj = obj["episode"]?.objectValue {
            eidField = FieldReader.string("eid", in: episodeObj)
        } else if let ownerObj = obj["owner"]?.objectValue,
                  ownerObj["type"]?.stringValue == "EPISODE"
        {
            eidField = FieldReader.string("id", in: ownerObj)
        } else if obj["episode"] == .null {
            eidField = (nil, .explicitNull, true)
        } else {
            eidField = (nil, .missing, true)
        }

        guard idField.valid, eidField.valid, collectedAtField.valid, textField.valid else {
            throw ExporterError.invalidResponseShape(operation: source)
        }
        return FavoriteCommentRecord(
            id: idField.value,
            eid: eidField.value,
            collectedAt: collectedAtField.value,
            text: textField.value,
            fieldStates: FavoriteCommentFieldStates(
                id: idField.state,
                eid: eidField.state,
                collectedAt: collectedAtField.state,
                text: textField.state
            )
        )
    }

    public static func parsePlayHistoryEntry(
        _ entry: JSONValue,
        sourceIndex: Int,
        episodeOccurrences: inout [String: Int],
        source: String
    ) throws -> PlayHistoryRecord {
        guard let obj = entry.objectValue, let episode = obj["episode"]?.objectValue else {
            throw ExporterError.invalidResponseShape(operation: source)
        }
        let eidField = FieldReader.string("eid", in: episode)
        let directPid = FieldReader.string("pid", in: episode)
        let podcastObj = episode["podcast"]?.objectValue
        let nestedPid = podcastObj.map { FieldReader.string("pid", in: $0) }
        let pidField: (value: String?, state: FieldState, valid: Bool)
        if directPid.state != .missing {
            if let nestedPid,
               let dPid = directPid.value,
               let nPid = nestedPid.value,
               dPid != nPid
            {
                throw ExporterError.invalidResponseShape(operation: source)
            }
            pidField = directPid
        } else if let nestedPid {
            pidField = nestedPid
        } else {
            pidField = (nil, .missing, true)
        }

        let titleField = FieldReader.string("title", in: episode)
        let podcastTitleField: (value: String?, state: FieldState, valid: Bool)
        if let podcastObj {
            podcastTitleField = FieldReader.string("title", in: podcastObj)
        } else if episode["podcast"] == .null {
            podcastTitleField = (nil, .explicitNull, true)
        } else {
            podcastTitleField = (nil, .missing, true)
        }

        let durationField = FieldReader.nonNegativeInt("duration", in: episode)
        let finishedField = FieldReader.boolean("isFinished", in: episode)

        guard eidField.valid,
              pidField.valid,
              titleField.valid,
              podcastTitleField.valid,
              durationField.valid,
              finishedField.valid
        else {
            throw ExporterError.invalidResponseShape(operation: source)
        }

        let occurrence: Int
        let isDuplicate: Bool
        if let eid = eidField.value, !eid.isEmpty {
            let nextCount = (episodeOccurrences[eid] ?? 0) + 1
            episodeOccurrences[eid] = nextCount
            occurrence = nextCount
            isDuplicate = nextCount > 1
        } else {
            occurrence = 1
            isDuplicate = false
        }

        return PlayHistoryRecord(
            sourceIndex: sourceIndex,
            eid: eidField.value,
            pid: pidField.value,
            title: titleField.value,
            podcastTitle: podcastTitleField.value,
            durationSeconds: durationField.value,
            isFinished: finishedField.value,
            isDuplicateEpisode: isDuplicate,
            occurrenceIndex: occurrence,
            fieldStates: PlayHistoryFieldStates(
                eid: eidField.state,
                pid: pidField.state,
                title: titleField.state,
                podcastTitle: podcastTitleField.state,
                durationSeconds: durationField.state,
                isFinished: finishedField.state
            )
        )
    }

    public struct ProgressBatchOutcome: Sendable {
        public let records: [EpisodeProgressRecord]
        public let returnedValidCount: Int
        public let notReturnedCount: Int
        public let anomalies: [ProgressAnomaly]
    }

    public static func parseProgressBatch(
        _ root: JSONValue,
        requestedBatch: [(eid: String, expectedPid: String?)],
        seenAcrossBatches: inout Set<String>
    ) throws -> ProgressBatchOutcome {
        guard let rootObj = root.objectValue else {
            throw ExporterError.invalidResponseShape(operation: AllowedOperation.episodeProgress.rawValue)
        }
        let rowsArray: [JSONValue]
        if let direct = rootObj["data"]?.arrayValue {
            rowsArray = direct
        } else if let nested = rootObj["data"]?.objectValue?["data"]?.arrayValue {
            rowsArray = nested
        } else {
            throw ExporterError.invalidResponseShape(operation: AllowedOperation.episodeProgress.rawValue)
        }

        let expectedByEid = Dictionary(uniqueKeysWithValues: requestedBatch.map { ($0.eid, $0.expectedPid) })
        let requestedSet = Set(requestedBatch.map(\.eid))
        var validByEid: [String: EpisodeProgressRecord] = [:]
        var rejectedByEid: [String: EpisodeProgressRecord] = [:]
        var anomalies: [ProgressAnomaly] = []

        for rowValue in rowsArray {
            guard let row = rowValue.objectValue else {
                anomalies.append(ProgressAnomaly(reason: "malformed_row", eid: nil, detail: "row is not a JSON object"))
                continue
            }
            let eidField = FieldReader.string("eid", in: row)
            guard eidField.valid, let rawEid = eidField.value, !rawEid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                anomalies.append(ProgressAnomaly(reason: "invalid_eid", eid: nil, detail: "progress row missing valid eid"))
                continue
            }
            let eid = rawEid.trimmingCharacters(in: .whitespacesAndNewlines)

            guard requestedSet.contains(eid) else {
                anomalies.append(ProgressAnomaly(reason: "unrequested_eid", eid: eid, detail: "server returned unrequested eid"))
                continue
            }
            if seenAcrossBatches.contains(eid) || validByEid[eid] != nil || rejectedByEid[eid] != nil {
                anomalies.append(ProgressAnomaly(reason: "duplicate_eid", eid: eid, detail: "server returned duplicate progress row"))
                continue
            }

            let pidField = FieldReader.string("pid", in: row)
            let expectedPid = expectedByEid[eid] ?? nil
            if !pidField.valid || pidField.value == nil || (expectedPid != nil && pidField.value != expectedPid) {
                let reason = "pid_mismatch"
                anomalies.append(ProgressAnomaly(reason: reason, eid: eid, detail: "progress pid did not match history pid"))
                rejectedByEid[eid] = EpisodeProgressRecord(
                    eid: eid,
                    pid: pidField.value,
                    recordStatus: .rejectedAnomaly,
                    progressSeconds: nil,
                    playedAt: nil,
                    fieldStates: nil,
                    anomalyReason: reason
                )
                seenAcrossBatches.insert(eid)
                continue
            }

            let progressField = FieldReader.nonNegativeInt("progress", in: row)
            let playedAtField = FieldReader.string("playedAt", in: row)
            guard progressField.valid, playedAtField.valid else {
                let reason = "invalid_progress_field_type"
                anomalies.append(ProgressAnomaly(reason: reason, eid: eid, detail: "progress or playedAt had unexpected type"))
                rejectedByEid[eid] = EpisodeProgressRecord(
                    eid: eid,
                    pid: pidField.value,
                    recordStatus: .rejectedAnomaly,
                    progressSeconds: nil,
                    playedAt: nil,
                    fieldStates: nil,
                    anomalyReason: reason
                )
                seenAcrossBatches.insert(eid)
                continue
            }

            seenAcrossBatches.insert(eid)
            validByEid[eid] = EpisodeProgressRecord(
                eid: eid,
                pid: pidField.value,
                recordStatus: .returned,
                progressSeconds: progressField.value,
                playedAt: playedAtField.value,
                fieldStates: EpisodeProgressFieldStates(
                    progressSeconds: progressField.state,
                    playedAt: playedAtField.state
                ),
                anomalyReason: nil
            )
        }

        var ordered: [EpisodeProgressRecord] = []
        var returnedValidCount = 0
        var notReturnedCount = 0
        for item in requestedBatch {
            if let valid = validByEid[item.eid] {
                ordered.append(valid)
                returnedValidCount += 1
            } else if let rejected = rejectedByEid[item.eid] {
                ordered.append(rejected)
            } else {
                seenAcrossBatches.insert(item.eid)
                notReturnedCount += 1
                ordered.append(
                    EpisodeProgressRecord(
                        eid: item.eid,
                        pid: item.expectedPid,
                        recordStatus: .notReturned,
                        progressSeconds: nil,
                        playedAt: nil,
                        fieldStates: nil,
                        anomalyReason: nil
                    )
                )
            }
        }

        return ProgressBatchOutcome(
            records: ordered,
            returnedValidCount: returnedValidCount,
            notReturnedCount: notReturnedCount,
            anomalies: anomalies
        )
    }
}
