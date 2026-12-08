import Darwin
import Foundation

public struct HistorySnapshot: Decodable, Sendable {
    public struct HistoryRow: Decodable, Sendable {
        public let eid: String?
        public let pid: String?
        public let title: String?
        public let podcastTitle: String?
    }
    public struct Progress: Decodable, Sendable {
        public struct Fields: Decodable, Sendable { public let progressSeconds: String }
        public let eid: String
        public let recordStatus: String
        public let progressSeconds: Int?
        public let fieldStates: Fields?
    }
    public struct Source: Decodable, Sendable {
        public struct SourceError: Decodable, Sendable {}
        public let pagesSucceeded: Int?
        public let rowCount: Int?
        public let hasMore: Bool?
        public let hasMoreState: String?
        public let stopReason: String?
        public let error: SourceError?
    }
    private struct Records: Decodable { let playHistory: [HistoryRow]; let episodeProgress: [Progress] }
    private struct Sources: Decodable { let playHistory: Source? }
    private struct Metadata: Decodable { let sources: Sources }
    public let schemaVersion: String
    public let exportedAt: String
    public let history: [HistoryRow]
    public let progress: [Progress]
    private let progressIndex: [String: [Progress]]
    public let source: Source?

    private enum CodingKeys: String, CodingKey { case schemaVersion, exportedAt, records, metadata }
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decode(String.self, forKey: .schemaVersion)
        exportedAt = try container.decode(String.self, forKey: .exportedAt)
        let records = try container.decode(Records.self, forKey: .records)
        history = records.playHistory
        progress = records.episodeProgress
        progressIndex = Dictionary(grouping: records.episodeProgress, by: \.eid)
        source = (try? container.decode(Metadata.self, forKey: .metadata))?.sources.playHistory
    }
    public var coverage: String {
        guard let source, source.rowCount == history.count, let pages = source.pagesSucceeded, pages >= 0, let stop = source.stopReason, let state = source.hasMoreState else { return "unknown" }
        if stop == "exhausted", state == "exhausted", source.hasMore == false, source.error == nil, pages > 0 { return "complete" }
        if stop == "max_pages_reached", state == "more_available", source.hasMore == true, source.error == nil { return "partial" }
        if ["cursor_anomaly", "shape_anomaly", "request_failed"].contains(stop), state == "unknown", source.hasMore == nil { return "partial" }
        return "unknown"
    }
    public enum ProgressMatch: Sendable {
        case missing
        case ambiguous
        case matched(Progress)
    }
    public func progress(forEpisodeID id: String?, exact: Bool = false) -> ProgressMatch {
        guard let id, !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .missing }
        let key = exact ? id : id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let matches = progressIndex[key] else { return .missing }
        guard matches.count == 1, let progress = matches.first else { return .ambiguous }
        return .matched(progress)
    }
    public static func load(path: String) throws -> HistorySnapshot {
        let fd = open(path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW_ANY)
        guard fd >= 0 else { throw History.Failure.io("Cannot open input file") }
        defer { _ = close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size <= 10 * 1024 * 1024 else { throw History.Failure.io("Input must be a regular file no larger than 10 MiB") }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        while true {
            let count = read(fd, &buffer, buffer.count)
            if count == 0 { break }
            if count < 0 { if errno == EINTR { continue }; throw History.Failure.io("Cannot read input file") }
            data.append(contentsOf: buffer.prefix(count))
            guard data.count <= 10 * 1024 * 1024 else { throw History.Failure.io("Input exceeds 10 MiB") }
        }
        guard let snapshot = try? JSONDecoder().decode(HistorySnapshot.self, from: data), snapshot.schemaVersion == "1.0.0" else { throw History.Failure.io("Invalid or unsupported export JSON") }
        return snapshot
    }
}

enum History {
    enum Failure: Error { case invalid(String), io(String) }
    struct Request { let input: String; let limit: Int; let fields: [String]; let exactID: Bool }
    static let allowed = ["eid", "title", "podcast_title", "progress_seconds", "progress_status"]
    static func parse(_ args: [String]) throws -> Request {
        guard args.count >= 2, args[0] == "history", ["list", "recent"].contains(args[1]) else { throw Failure.invalid("Unknown command") }
        let recent = args[1] == "recent"
        var flags: [String: String] = [:]
        var i = 2
        while i < args.count {
            let flag = args[i]
            guard (recent ? ["--input", "--fields"] : ["--input", "--limit", "--fields"]).contains(flag), flags[flag] == nil, i + 1 < args.count, !args[i + 1].isEmpty, !args[i + 1].hasPrefix("--") else { throw Failure.invalid("Invalid option or missing value") }
            flags[flag] = args[i + 1]; i += 2
        }
        guard let input = flags["--input"], input.range(of: "^[A-Za-z][A-Za-z0-9+.-]*:", options: .regularExpression) == nil else { throw Failure.invalid("--input requires a local file") }
        let limit: Int
        if let raw = flags["--limit"] { guard let value = Int(raw), (1...100).contains(value) else { throw Failure.invalid("--limit requires 1 to 100") }; limit = value } else { limit = recent ? 1 : 20 }
        let fields = flags["--fields"].map { $0.components(separatedBy: ",") } ?? allowed
        guard !fields.isEmpty, Set(fields).count == fields.count, fields.allSatisfy(allowed.contains) else { throw Failure.invalid("Invalid --fields") }
        return Request(input: input, limit: limit, fields: fields, exactID: recent)
    }
    static func run(_ request: Request) throws -> (Value, Int32) {
        let snapshot = try HistorySnapshot.load(path: request.input)
        let rows: [Value] = snapshot.history.prefix(request.limit).map { row in
            let match = snapshot.progress(forEpisodeID: row.eid, exact: request.exactID)
            let progress: HistorySnapshot.Progress?
            let status: String
            if case .matched(let found) = match {
                progress = found
                if found.recordStatus == "returned" {
                    let field = found.fieldStates?.progressSeconds ?? "unknown"
                    if field == "present" { status = found.progressSeconds.map { $0 >= 0 ? "present" : "unknown" } ?? "unknown" }
                    else { status = ["missing", "explicit_null"].contains(field) ? field : "unknown" }
                } else {
                    status = ["not_returned", "unverified_request_failed", "rejected_anomaly"].contains(found.recordStatus) ? found.recordStatus : "unknown"
                }
            } else {
                progress = nil
                if case .ambiguous = match { status = "ambiguous" } else { status = "unknown" }
            }
            let values: [String: Value] = ["eid": row.eid.map(Value.string) ?? .null, "title": row.title.map(Value.string) ?? .null, "podcast_title": row.podcastTitle.map(Value.string) ?? .null, "progress_seconds": (status == "present" ? progress?.progressSeconds.map { .integer($0) } : nil) ?? .null, "progress_status": .string(status)]
            return .object(request.fields.map { ($0, values[$0]!) })
        }
        let value: Value = .object([("source", .string("local_export")), ("exported_at", .string(snapshot.exportedAt)), ("returned", .number(Double(rows.count))), ("local_history_count", .number(Double(snapshot.history.count))), ("truncated", .bool(snapshot.history.count > rows.count)), ("history_coverage", .string(snapshot.coverage)), ("rows", .array(rows))])
        return (value, snapshot.coverage == "complete" ? 0 : 1)
    }
}

extension History {
    static func summary(_ args: [String]) throws -> (Value, Int32) {
        guard args.count == 4, args[0] == "history", args[1] == "summary", args[2] == "--input", !args[3].isEmpty, !args[3].hasPrefix("--"), args[3].range(of: "^[A-Za-z][A-Za-z0-9+.-]*:", options: .regularExpression) == nil else { throw Failure.invalid("--input requires a local file") }
        let snapshot = try HistorySnapshot.load(path: args[3])
        func counts(_ ids: [String?]) -> (Int, Int, Int) {
            var seen = Set<String>()
            var missing = 0
            var duplicates = 0
            for id in ids {
                guard let id = id?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else { missing += 1; continue }
                if !seen.insert(id).inserted { duplicates += 1 }
            }
            return (seen.count, missing, duplicates)
        }
        let episodes = counts(snapshot.history.map(\.eid))
        let podcasts = counts(snapshot.history.map(\.pid))
        let value: Value = .object([("source", .string("local_export")), ("exported_at", .string(snapshot.exportedAt)), ("local_history_count", .integer(snapshot.history.count)), ("distinct_episode_count", .integer(episodes.0)), ("missing_episode_id_count", .integer(episodes.1)), ("duplicate_episode_id_count", .integer(episodes.2)), ("distinct_podcast_count", .integer(podcasts.0)), ("missing_podcast_id_count", .integer(podcasts.1)), ("duplicate_podcast_id_count", .integer(podcasts.2)), ("history_coverage", .string(snapshot.coverage))])
        return (value, snapshot.coverage == "complete" ? 0 : 1)
    }
}
