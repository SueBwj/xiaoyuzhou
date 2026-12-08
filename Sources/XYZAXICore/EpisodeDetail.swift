import Foundation

// This offline model accepts supplied detail data only; it does not retrieve episodes.
enum EpisodeDetail {
    enum Failure: Error, Equatable {
        case invalidRequestID
        case invalidResponse
        case missingID
        case mismatchedID
    }

    private struct Envelope: Decodable {
        let data: Record
    }
    private struct Record: Decodable {
        let eid: String?
        let title: String?
        let description: String?
        let shownotes: String?
    }

    static func render(requestedID: String, response: Data, full: Bool = false) throws -> Value {
        guard !requestedID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Failure.invalidRequestID }
        let record: Record
        do { record = try JSONDecoder().decode(Envelope.self, from: response).data }
        catch { throw Failure.invalidResponse }
        guard let id = record.eid, !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Failure.missingID }
        guard id == requestedID else { throw Failure.mismatchedID }
        let description = record.description.map { full ? $0 : String($0.prefix(1000)) }
        let shownotes = record.shownotes.map { full ? $0 : String($0.prefix(1000)) }
        return .object([
            ("eid", .string(id)),
            ("title", record.title.map(Value.string) ?? .null),
            ("description", description.map(Value.string) ?? .null),
            ("description_truncated", .bool((record.description?.count ?? 0) > (description?.count ?? 0))),
            ("shownotes", shownotes.map(Value.string) ?? .null),
            ("shownotes_truncated", .bool((record.shownotes?.count ?? 0) > (shownotes?.count ?? 0)))
        ])
    }
}
