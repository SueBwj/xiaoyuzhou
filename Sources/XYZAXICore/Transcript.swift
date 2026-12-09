import Darwin
import Foundation
import XiaoyuzhouExporterCore

enum Transcript {
    struct Segment: Decodable {
        let startMs: Int64
        let text: String
    }

    enum Failure: Error {
        case invalid(String)
        case io(String)
        case malformedTranscript(String)
    }

    struct Request {
        let action: String
        let input: String?
        let eid: String?
        let output: String?
        let fileFormat: String
        let from: Double?
        let to: Double?
        let full: Bool
        let keyword: String?
        let context: Int
        let limit: Int
    }

    static func parse(_ args: [String]) throws -> Request {
        guard args.count >= 2, args[0] == "transcript", ["view", "search", "export"].contains(args[1]) else {
            throw Failure.invalid("Unknown command")
        }
        let action = args[1]
        var flags: [String: String] = [:]
        var full = false
        var keyword: String?
        var i = 2
        while i < args.count {
            let arg = args[i]
            if arg == "--full" {
                guard action == "view", !full else { throw Failure.invalid("Invalid or repeated --full") }
                full = true
                i += 1
                continue
            }
            if arg.hasPrefix("--") {
                let allowed = ["--input", "--eid", "--from", "--to"]
                    + (action == "export" ? ["--output", "--file-format"] : [])
                    + (action == "search" ? ["--context", "--limit"] : [])
                guard allowed.contains(arg),
                      flags[arg] == nil,
                      i + 1 < args.count,
                      !args[i + 1].hasPrefix("--"),
                      !args[i + 1].isEmpty else {
                    throw Failure.invalid("Invalid option or missing value")
                }
                flags[arg] = args[i + 1]
                i += 2
                continue
            }
            guard action == "search", keyword == nil, !arg.isEmpty else {
                throw Failure.invalid("Unexpected argument")
            }
            keyword = arg
            i += 1
        }

        let input = flags["--input"]
        let eid = flags["--eid"]
        if input != nil && eid != nil {
            throw Failure.invalid("--input and --eid are mutually exclusive")
        }
        guard input != nil || eid != nil else {
            throw Failure.invalid("--input or --eid is required")
        }
        if let eid, !XYZAXINetworkPolicy.isValidResourceID(eid) {
            throw Failure.invalid("Invalid --eid")
        }
        guard action != "search" || keyword != nil else { throw Failure.invalid("A search keyword is required") }
        guard action != "export" || flags["--output"] != nil else { throw Failure.invalid("--output is required") }

        let fileFormat = flags["--file-format"] ?? "markdown"
        guard ["markdown", "json"].contains(fileFormat) else {
            throw Failure.invalid("--file-format requires markdown or json")
        }

        func seconds(_ flag: String) throws -> Double? {
            guard let value = flags[flag] else { return nil }
            guard let result = Double(value), result.isFinite, result >= 0, result <= Double(Int64.max) / 1000 else {
                throw Failure.invalid("Invalid time")
            }
            return result
        }

        let from = try seconds("--from")
        let to = try seconds("--to")
        if let from, let to, from >= to {
            throw Failure.invalid("--from must be less than --to")
        }

        func integer(_ flag: String, default fallback: Int, range: ClosedRange<Int>) throws -> Int {
            guard let value = flags[flag] else { return fallback }
            guard let n = Int(value), range.contains(n) else { throw Failure.invalid("Invalid \(flag)") }
            return n
        }

        return Request(
            action: action,
            input: input,
            eid: eid,
            output: flags["--output"],
            fileFormat: fileFormat,
            from: from,
            to: to,
            full: full,
            keyword: keyword,
            context: try integer("--context", default: 0, range: 0...100),
            limit: try integer("--limit", default: 20, range: 1...1000)
        )
    }

    static func load(_ path: String) throws -> [Segment] {
        let fd = open(path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW)
        guard fd >= 0 else { throw Failure.io("Cannot open input file") }
        defer { _ = close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size <= 10 * 1024 * 1024 else {
            throw Failure.io("Input must be a regular file no larger than 10 MiB")
        }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        while true {
            let count = read(fd, &buffer, buffer.count)
            if count == 0 { break }
            if count < 0 {
                if errno == EINTR { continue }
                throw Failure.io("Cannot read input file")
            }
            data.append(contentsOf: buffer.prefix(count))
            guard data.count <= 10 * 1024 * 1024 else { throw Failure.io("Input exceeds 10 MiB") }
        }
        do {
            return try parseSegments(from: data)
        } catch Failure.malformedTranscript(let msg) {
            throw Failure.io(msg)
        }
    }

    static func parseSegments(from data: Data) throws -> [Segment] {
        let decoded: [Segment]
        do {
            decoded = try JSONDecoder().decode([Segment].self, from: data)
        } catch {
            throw Failure.malformedTranscript("Invalid transcript JSON")
        }
        guard decoded.allSatisfy({ $0.startMs >= 0 && $0.startMs <= 9_007_199_254_740_991 }) else {
            throw Failure.malformedTranscript("Invalid transcript timestamp")
        }
        let sorted = decoded.enumerated().sorted { a, b in
            a.element.startMs == b.element.startMs ? a.offset < b.offset : a.element.startMs < b.element.startMs
        }
        var result: [Segment] = []
        for item in sorted {
            let text = TextSanitizer.sanitizePlainText(item.element.text)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty { continue }
            if let last = result.last, last.startMs == item.element.startMs {
                result[result.count - 1] = Segment(startMs: last.startMs, text: last.text + " " + text)
            } else {
                result.append(Segment(startMs: item.element.startMs, text: text))
            }
        }
        return result
    }

    static func value(_ segments: [Segment]) -> Value {
        .array(segments.map { .object([("start_ms", .number(Double($0.startMs))), ("text", .string($0.text))]) })
    }

    static func run(_ request: Request) throws -> Value {
        guard let input = request.input else {
            throw Failure.invalid("--input is required for synchronous execution")
        }
        let all = try load(input)
        return try process(
            all,
            request: request,
            sourceFields: [("source", .string("local_file"))],
            helpCommand: "xyz-axi transcript view --input <file> --full"
        )
    }

    static func runRemote(
        _ request: Request,
        format: Format,
        dependencies: AuthServiceDependencies
    ) async -> Result {
        func failure(_ code: String, _ message: String) -> Result {
            let value: Value = .object([
                ("error", .string(message)),
                ("code", .string(code)),
                ("help", .array([.string("Run `xyz-axi transcript --help`")])),
            ])
            return Result(output: Renderer.render(value, format: format), exitCode: 1)
        }

        func validationError(_ message: String) -> Result {
            let value: Value = .object([
                ("error", .string(message)),
                ("code", .string("VALIDATION_ERROR")),
                ("help", .array([.string("Run `xyz-axi transcript --help`")])),
            ])
            return Result(output: Renderer.render(value, format: format), exitCode: 2)
        }

        guard let eid = request.eid else {
            return validationError("--eid is required for remote transcript execution")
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

        let mediaID: String
        do {
            let (episodeJSON, _) = try await client.performAuthenticatedRequest(
                operation: .episodeGet,
                queryItems: [URLQueryItem(name: "eid", value: eid)]
            )
            let parsedEpisode = try EpisodeDetail.parse(requestedID: eid, root: episodeJSON)
            guard let resolvedMediaID = parsedEpisode.transcriptMediaID else {
                return failure(
                    "TRANSCRIPT_MEDIA_ID_MISSING",
                    "Episode detail has no transcriptMediaId or mediaId; cannot request transcript"
                )
            }
            mediaID = resolvedMediaID
        } catch let err as ExporterError {
            return failure(err.code.uppercased(), err.description)
        } catch EpisodeDetail.Failure.mismatchedID {
            return failure("EPISODE_ID_MISMATCH", "Episode detail response eid did not match requested eid")
        } catch EpisodeDetail.Failure.missingID, EpisodeDetail.Failure.invalidResponse {
            return failure("INVALID_RESPONSE_SHAPE", "episode.get returned an unexpected response shape")
        } catch EpisodeDetail.Failure.invalidRequestID {
            return validationError("Invalid --eid")
        } catch {
            return failure("EPISODE_FETCH_FAILED", "Failed to fetch episode metadata for transcript")
        }

        let cdnURL: URL
        do {
            let (json, _) = try await client.performAuthenticatedRequest(
                operation: .episodeTranscriptGet,
                payload: ["eid": .string(eid), "mediaId": .string(mediaID)]
            )
            guard let rawURL = try extractTranscriptURL(from: json) else {
                return failure("TRANSCRIPT_NOT_AVAILABLE", "Episode has no transcript available")
            }
            guard let parsedURL = URL(string: rawURL) else {
                return failure("INVALID_RESPONSE_SHAPE", "episode_transcript.get returned an invalid transcript URL")
            }
            try XYZAXITranscriptCDNClient.validateCDNURL(parsedURL)
            cdnURL = parsedURL
        } catch let err as ExporterError {
            return failure(err.code.uppercased(), err.description)
        } catch {
            return failure("TRANSCRIPT_LOOKUP_FAILED", "Failed to resolve episode transcript URL")
        }

        let cdnData: Data
        do {
            cdnData = try await dependencies.transcriptCDNTransport.fetchTranscript(from: cdnURL)
        } catch TranscriptCDNError.payloadTooLarge(let limitBytes) {
            return failure(
                "TRANSCRIPT_TOO_LARGE",
                "Remote transcript exceeds \(limitBytes / (1024 * 1024)) MiB limit"
            )
        } catch let err as ExporterError {
            return failure(err.code.uppercased(), err.description)
        } catch {
            return failure("TRANSPORT_FAILURE", "Failed to download remote transcript")
        }

        do {
            let segments = try parseSegments(from: cdnData)
            let result = try process(
                segments,
                request: request,
                sourceFields: [
                    ("source", .string("remote_transcript")),
                    ("eid", .string(eid)),
                    ("media_id", .string(mediaID)),
                ],
                helpCommand: "xyz-axi transcript view --eid \(eid) --full"
            )
            return Result(output: Renderer.render(result, format: format), exitCode: 0)
        } catch Failure.malformedTranscript(let msg) {
            return failure("INVALID_RESPONSE_SHAPE", msg)
        } catch Failure.io(let msg) {
            return failure("LOCAL_IO_ERROR", msg)
        } catch Failure.invalid(let msg) {
            return validationError(msg)
        } catch {
            return failure("LOCAL_IO_ERROR", "Transcript operation failed")
        }
    }

    private static func extractTranscriptURL(from root: JSONValue) throws -> String? {
        let op = XYZAXIOperation.episodeTranscriptGet.rawValue
        guard let rootObj = root.objectValue else {
            throw ExporterError.invalidResponseShape(operation: op)
        }
        guard let outerData = rootObj["data"] else {
            throw ExporterError.invalidResponseShape(operation: op)
        }
        if case .null = outerData {
            return nil
        }
        guard let outerObj = outerData.objectValue else {
            throw ExporterError.invalidResponseShape(operation: op)
        }
        let targetObj: [String: JSONValue]
        if let nestedData = outerObj["data"], nestedData != .null {
            guard let nestedObj = nestedData.objectValue else {
                throw ExporterError.invalidResponseShape(operation: op)
            }
            targetObj = nestedObj
        } else {
            targetObj = outerObj
        }

        let urlField = FieldReader.string("transcriptUrl", in: targetObj)
        guard urlField.valid else {
            throw ExporterError.invalidResponseShape(operation: op)
        }
        guard let trimmed = urlField.value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func process(
        _ all: [Segment],
        request: Request,
        sourceFields: [(String, Value)],
        helpCommand: String
    ) throws -> Value {
        let scoped = all.filter { segment in
            let seconds = Double(segment.startMs) / 1000
            return (request.from == nil || seconds >= request.from!)
                && (request.to == nil || seconds < request.to!)
        }
        let selected: [Segment]
        var truncated = false
        var matches = 0
        if let keyword = request.keyword {
            let hits = scoped.indices.filter { scoped[$0].text.contains(keyword) }
            matches = hits.count
            let limited = hits.prefix(request.limit)
            truncated = hits.count > request.limit
            var indices = Set<Int>()
            for index in limited {
                let lo = max(0, index - request.context)
                let hi = min(scoped.count - 1, index + request.context)
                for n in lo...hi { indices.insert(n) }
            }
            selected = indices.sorted().map { scoped[$0] }
        } else if request.action == "view" && !request.full {
            var remaining = 1000
            var preview: [Segment] = []
            for segment in scoped {
                if remaining == 0 { break }
                let text = String(segment.text.prefix(remaining))
                preview.append(Segment(startMs: segment.startMs, text: text))
                remaining -= text.count
            }
            selected = preview
            truncated = selected.reduce(0) { $0 + $1.text.count } < scoped.reduce(0) { $0 + $1.text.count }
        } else {
            selected = scoped
        }

        if let output = request.output {
            let data: Data
            if request.fileFormat == "json" {
                data = try JSONSerialization.data(
                    withJSONObject: selected.map { ["startMs": $0.startMs, "text": $0.text] as [String: Any] },
                    options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                )
            } else {
                let text = selected.map { "[\($0.startMs) ms] \($0.text)" }.joined(separator: "\n\n")
                    + (selected.isEmpty ? "" : "\n")
                data = Data(text.utf8)
            }
            try writeNew(data, path: output)
        }

        var fields: [(String, Value)] = sourceFields
        fields.append(contentsOf: [
            ("segments_total", .number(Double(all.count))),
            ("characters", .number(Double(scoped.reduce(0) { $0 + $1.text.count }))),
            ("from_seconds", request.from.map(Value.number) ?? .null),
            ("to_seconds", request.to.map(Value.number) ?? .null),
            ("returned", .number(Double(selected.count))),
            ("truncated", .bool(truncated)),
        ])
        if request.action == "search" {
            fields.append(("matches", .number(Double(matches))))
        }
        if request.action == "view" && truncated {
            fields.append(("help", .array([.string("Run `\(helpCommand)`")])))
        }
        if let output = request.output {
            fields.append(("output", .string(output)))
            fields.append(("file_format", .string(request.fileFormat)))
        } else {
            fields.append(("segments", value(selected)))
        }
        return .object(fields)
    }

    static func writeNew(_ data: Data, path: String) throws {
        let url = URL(fileURLWithPath: path)
        let parent = url.deletingLastPathComponent()
        let temp = parent.appendingPathComponent(".xyz-axi-\(UUID().uuidString)").path
        let fd = open(temp, O_WRONLY | O_CREAT | O_EXCL, mode_t(0o600))
        guard fd >= 0 else { throw Failure.io("Cannot create export") }
        var closed = false
        defer {
            if !closed { _ = close(fd) }
            _ = unlink(temp)
        }
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if count < 0 {
                    if errno == EINTR { continue }
                    throw Failure.io("Cannot write export")
                }
                guard count > 0 else { throw Failure.io("Cannot write export") }
                offset += count
            }
        }
        guard fchmod(fd, 0o600) == 0, fsync(fd) == 0 else { throw Failure.io("Cannot sync export") }
        let status = close(fd)
        closed = true
        guard status == 0, link(temp, path) == 0 else {
            throw Failure.io("Cannot commit export; destination may already exist")
        }
    }
}
