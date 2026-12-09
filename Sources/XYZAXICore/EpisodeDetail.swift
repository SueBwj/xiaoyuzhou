import Foundation
import XiaoyuzhouExporterCore

enum EpisodeDetail {
    static let previewCharacterLimit = 1000

    enum Failure: Error, Equatable {
        case invalidRequestID
        case invalidResponse
        case missingID
        case mismatchedID
    }

    struct ParsedEpisode: Sendable, Equatable {
        let eid: String
        let pid: String?
        let podcastTitle: String?
        let title: String?
        let description: String?
        let shownotes: String?
        let durationSeconds: Int?
        let pubDate: String?
        let transcriptMediaID: String?
        let transcriptMediaIDSource: String?
    }

    static func parse(requestedID: String, response: Data) throws -> ParsedEpisode {
        let trimmedRequest = try validatedRequestID(requestedID)
        let root: JSONValue
        do {
            root = try JSONValue.parse(data: response)
        } catch {
            throw Failure.invalidResponse
        }
        return try parse(trimmedRequest: trimmedRequest, root: root)
    }

    static func parse(requestedID: String, root: JSONValue) throws -> ParsedEpisode {
        let trimmedRequest = try validatedRequestID(requestedID)
        return try parse(trimmedRequest: trimmedRequest, root: root)
    }

    private static func validatedRequestID(_ requestedID: String) throws -> String {
        let trimmedRequest = requestedID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedRequest.isEmpty, XYZAXINetworkPolicy.isValidResourceID(trimmedRequest) else {
            throw Failure.invalidRequestID
        }
        return trimmedRequest
    }

    private static func parse(trimmedRequest: String, root: JSONValue) throws -> ParsedEpisode {
        guard let rootObj = root.objectValue,
              let recordObj = rootObj["data"]?.objectValue else {
            throw Failure.invalidResponse
        }

        let eidField = FieldReader.string("eid", in: recordObj)
        guard eidField.valid else { throw Failure.invalidResponse }
        guard let rawID = eidField.value else { throw Failure.missingID }
        let id = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { throw Failure.missingID }
        guard id == trimmedRequest else { throw Failure.mismatchedID }

        let titleField = FieldReader.string("title", in: recordObj)
        let descriptionField = FieldReader.string("description", in: recordObj)
        let shownotesField = FieldReader.string("shownotes", in: recordObj)
        let durationField = FieldReader.nonNegativeInt("duration", in: recordObj)
        let pubDateField = FieldReader.string("pubDate", in: recordObj)
        guard titleField.valid,
              descriptionField.valid,
              shownotesField.valid,
              durationField.valid,
              pubDateField.valid else {
            throw Failure.invalidResponse
        }

        let podcastObj: [String: JSONValue]?
        if let rawPodcast = recordObj["podcast"] {
            if case .null = rawPodcast {
                podcastObj = nil
            } else if let obj = rawPodcast.objectValue {
                podcastObj = obj
            } else {
                throw Failure.invalidResponse
            }
        } else {
            podcastObj = nil
        }

        var pidField = FieldReader.string("pid", in: recordObj)
        if pidField.valid, pidField.value == nil, let podcastObj {
            pidField = FieldReader.string("pid", in: podcastObj)
        }
        let podcastTitleField = podcastObj.map { FieldReader.string("title", in: $0) } ?? (nil, .missing, true)
        guard pidField.valid, podcastTitleField.valid else {
            throw Failure.invalidResponse
        }

        let (mediaID, mediaIDSource) = try extractTranscriptMediaID(from: recordObj)

        return ParsedEpisode(
            eid: id,
            pid: nonEmptyCleanPlain(pidField.value),
            podcastTitle: nonEmptyCleanPlain(podcastTitleField.value),
            title: titleField.value.map(TextSanitizer.sanitizePlainText),
            description: descriptionField.value.map(TextSanitizer.sanitizeHTMLText),
            shownotes: shownotesField.value.map(TextSanitizer.sanitizeHTMLText),
            durationSeconds: durationField.value,
            pubDate: nonEmptyCleanPlain(pubDateField.value),
            transcriptMediaID: mediaID,
            transcriptMediaIDSource: mediaIDSource
        )
    }

    static func render(requestedID: String, response: Data, full: Bool = false) throws -> Value {
        let parsed = try parse(requestedID: requestedID, response: response)
        return render(parsed: parsed, full: full)
    }

    static func render(requestedID: String, root: JSONValue, full: Bool = false) throws -> Value {
        let parsed = try parse(requestedID: requestedID, root: root)
        return render(parsed: parsed, full: full)
    }

    private static func render(parsed: ParsedEpisode, full: Bool) -> Value {

        let descriptionRendered = parsed.description.map { full ? $0 : String($0.prefix(previewCharacterLimit)) }
        let shownotesRendered = parsed.shownotes.map { full ? $0 : String($0.prefix(previewCharacterLimit)) }
        let descriptionTotal = parsed.description?.count
        let shownotesTotal = parsed.shownotes?.count
        let descriptionTruncated = (descriptionTotal ?? 0) > (descriptionRendered?.count ?? 0)
        let shownotesTruncated = (shownotesTotal ?? 0) > (shownotesRendered?.count ?? 0)
        let truncated = descriptionTruncated || shownotesTruncated

        var fields: [(String, Value)] = [
            ("eid", .string(parsed.eid)),
            ("title", parsed.title.map(Value.string) ?? .null),
            ("pid", parsed.pid.map(Value.string) ?? .null),
            ("podcast_title", parsed.podcastTitle.map(Value.string) ?? .null),
            ("duration_seconds", parsed.durationSeconds.map(Value.integer) ?? .null),
            ("pub_date", parsed.pubDate.map(Value.string) ?? .null),
            ("has_transcript_media_id", .bool(parsed.transcriptMediaID != nil)),
            ("description", descriptionRendered.map(Value.string) ?? .null),
            ("description_characters", descriptionTotal.map(Value.integer) ?? .null),
            ("description_truncated", .bool(descriptionTruncated)),
            ("shownotes", shownotesRendered.map(Value.string) ?? .null),
            ("shownotes_characters", shownotesTotal.map(Value.integer) ?? .null),
            ("shownotes_truncated", .bool(shownotesTruncated)),
            ("truncated", .bool(truncated)),
        ]
        if truncated {
            fields.append(("help", .array([.string("Run `xyz-axi episode view \(parsed.eid) --full`")])))
        }
        return .object(fields)
    }

    private static func extractTranscriptMediaID(from recordObj: [String: JSONValue]) throws -> (String?, String?) {
        let topField = FieldReader.string("transcriptMediaId", in: recordObj)
        guard topField.valid else { throw Failure.invalidResponse }
        if let value = nonEmptyCleanPlain(topField.value) {
            return (value, "transcriptMediaId")
        }

        if let rawTranscript = recordObj["transcript"], rawTranscript != .null {
            guard let transcriptObj = rawTranscript.objectValue else { throw Failure.invalidResponse }
            let nestedField = FieldReader.string("mediaId", in: transcriptObj)
            guard nestedField.valid else { throw Failure.invalidResponse }
            if let value = nonEmptyCleanPlain(nestedField.value) {
                return (value, "transcript.mediaId")
            }
        }

        if let rawMedia = recordObj["media"], rawMedia != .null {
            guard let mediaObj = rawMedia.objectValue else { throw Failure.invalidResponse }
            let mediaField = FieldReader.string("id", in: mediaObj)
            guard mediaField.valid else { throw Failure.invalidResponse }
            if let value = nonEmptyCleanPlain(mediaField.value), !value.contains("://") {
                return (value, "media.id")
            }
        }

        return (nil, nil)
    }

    private static func nonEmptyCleanPlain(_ value: String?) -> String? {
        guard let value else { return nil }
        let cleaned = TextSanitizer.sanitizePlainText(value).trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : cleaned
    }
}
