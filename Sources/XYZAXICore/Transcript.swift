import Darwin
import Foundation

enum Transcript {
    struct Segment: Decodable {
        let startMs: Int64
        let text: String
    }
    enum Failure: Error { case invalid(String), io(String) }
    struct Request {
        let action: String
        let input: String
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
        guard args.count >= 2, args[0] == "transcript", ["view", "search", "export"].contains(args[1]) else { throw Failure.invalid("Unknown command") }
        let action = args[1]
        var flags: [String: String] = [:]
        var full = false
        var keyword: String?
        var i = 2
        while i < args.count {
            let arg = args[i]
            if arg == "--full" {
                guard action == "view", !full else { throw Failure.invalid("Invalid or repeated --full") }
                full = true; i += 1; continue
            }
            if arg.hasPrefix("--") {
                let allowed = ["--input", "--from", "--to"] + (action == "export" ? ["--output", "--file-format"] : []) + (action == "search" ? ["--context", "--limit"] : [])
                guard allowed.contains(arg), flags[arg] == nil, i + 1 < args.count, !args[i + 1].hasPrefix("--"), !args[i + 1].isEmpty else { throw Failure.invalid("Invalid option or missing value") }
                flags[arg] = args[i + 1]; i += 2; continue
            }
            guard action == "search", keyword == nil, !arg.isEmpty else { throw Failure.invalid("Unexpected argument") }
            keyword = arg; i += 1
        }
        guard let input = flags["--input"], !input.isEmpty else { throw Failure.invalid("--input is required") }
        guard action != "search" || keyword != nil else { throw Failure.invalid("A search keyword is required") }
        guard action != "export" || flags["--output"] != nil else { throw Failure.invalid("--output is required") }
        let fileFormat = flags["--file-format"] ?? "markdown"
        guard ["markdown", "json"].contains(fileFormat) else { throw Failure.invalid("--file-format requires markdown or json") }
        func seconds(_ flag: String) throws -> Double? {
            guard let value = flags[flag] else { return nil }
            guard let result = Double(value), result.isFinite, result >= 0, result <= Double(Int64.max) / 1000 else { throw Failure.invalid("Invalid time") }
            return result
        }
        let from = try seconds("--from"), to = try seconds("--to")
        if let from, let to, from >= to { throw Failure.invalid("--from must be less than --to") }
        func integer(_ flag: String, default fallback: Int, range: ClosedRange<Int>) throws -> Int {
            guard let value = flags[flag] else { return fallback }
            guard let n = Int(value), range.contains(n) else { throw Failure.invalid("Invalid \(flag)") }
            return n
        }
        return Request(action: action, input: input, output: flags["--output"], fileFormat: fileFormat, from: from, to: to, full: full, keyword: keyword, context: try integer("--context", default: 0, range: 0...100), limit: try integer("--limit", default: 20, range: 1...1000))
    }

    static func load(_ path: String) throws -> [Segment] {
        let fd = open(path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW)
        guard fd >= 0 else { throw Failure.io("Cannot open input file") }
        defer { _ = close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size <= 10 * 1024 * 1024 else { throw Failure.io("Input must be a regular file no larger than 10 MiB") }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        while true {
            let count = read(fd, &buffer, buffer.count)
            if count == 0 { break }
            if count < 0 { if errno == EINTR { continue }; throw Failure.io("Cannot read input file") }
            data.append(contentsOf: buffer.prefix(count))
            guard data.count <= 10 * 1024 * 1024 else { throw Failure.io("Input exceeds 10 MiB") }
        }
        let decoded: [Segment]
        do { decoded = try JSONDecoder().decode([Segment].self, from: data) }
        catch { throw Failure.io("Invalid transcript JSON") }
        guard decoded.allSatisfy({ $0.startMs >= 0 && $0.startMs <= 9_007_199_254_740_991 }) else { throw Failure.io("Invalid transcript timestamp") }
        let sorted = decoded.enumerated().sorted { a, b in a.element.startMs == b.element.startMs ? a.offset < b.offset : a.element.startMs < b.element.startMs }
        var result: [Segment] = []
        for item in sorted {
            let text = String(item.element.text.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) || $0 == "\n" || $0 == "\t" }).trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty { continue }
            if let last = result.last, last.startMs == item.element.startMs {
                result[result.count - 1] = Segment(startMs: last.startMs, text: last.text + " " + text)
            } else { result.append(Segment(startMs: item.element.startMs, text: text)) }
        }
        return result
    }

    static func value(_ segments: [Segment]) -> Value {
        .array(segments.map { .object([("start_ms", .number(Double($0.startMs))), ("text", .string($0.text))]) })
    }
    static func run(_ request: Request) throws -> Value {
        let all = try load(request.input)
        let scoped = all.filter { segment in
            let seconds = Double(segment.startMs) / 1000
            return (request.from == nil || seconds >= request.from!) && (request.to == nil || seconds < request.to!)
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
                let lo = max(0, index - request.context), hi = min(scoped.count - 1, index + request.context)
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
        } else { selected = scoped }
        if let output = request.output {
            let data: Data
            if request.fileFormat == "json" {
                data = try JSONSerialization.data(withJSONObject: selected.map { ["startMs": $0.startMs, "text": $0.text] as [String: Any] }, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            } else {
                let text = selected.map { "[\($0.startMs) ms] \($0.text)" }.joined(separator: "\n\n") + (selected.isEmpty ? "" : "\n")
                data = Data(text.utf8)
            }
            try writeNew(data, path: output)
        }
        var fields: [(String, Value)] = [("source", .string("local_file")), ("segments_total", .number(Double(all.count))), ("characters", .number(Double(scoped.reduce(0) { $0 + $1.text.count }))), ("from_seconds", request.from.map(Value.number) ?? .null), ("to_seconds", request.to.map(Value.number) ?? .null), ("returned", .number(Double(selected.count))), ("truncated", .bool(truncated))]
        if request.action == "search" { fields.append(("matches", .number(Double(matches)))) }
        if request.action == "view" && truncated { fields.append(("help", .array([.string("Run `xyz-axi transcript view --input <file> --full`")]))) }
        if let output = request.output { fields.append(("output", .string(output))); fields.append(("file_format", .string(request.fileFormat))) }
        else { fields.append(("segments", value(selected))) }
        return .object(fields)
    }
    static func writeNew(_ data: Data, path: String) throws {
        let url = URL(fileURLWithPath: path)
        let parent = url.deletingLastPathComponent()
        let temp = parent.appendingPathComponent(".xyz-axi-\(UUID().uuidString)").path
        let fd = open(temp, O_WRONLY | O_CREAT | O_EXCL, mode_t(0o600))
        guard fd >= 0 else { throw Failure.io("Cannot create export") }
        var closed = false
        defer { if !closed { _ = close(fd) }; _ = unlink(temp) }
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if count < 0 { if errno == EINTR { continue }; throw Failure.io("Cannot write export") }
                guard count > 0 else { throw Failure.io("Cannot write export") }
                offset += count
            }
        }
        guard fchmod(fd, 0o600) == 0, fsync(fd) == 0 else { throw Failure.io("Cannot sync export") }
        let status = close(fd); closed = true
        guard status == 0, link(temp, path) == 0 else { throw Failure.io("Cannot commit export; destination may already exist") }
    }
}
