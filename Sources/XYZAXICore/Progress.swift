import Foundation
import XiaoyuzhouExporterCore

enum ProgressCommands {
    static func helpValue(subcommand: String?) -> Value {
        switch subcommand {
        case "set":
            return .object([
                ("usage", .string("xyz-axi progress set <eid> --seconds <N> [--format toon|json]")),
                ("description", .string("Update playback progress for an episode via /v1/playback-progress/update with RFC 3339 Local-Time")),
                ("options", .array([
                    .string("<eid>: required episode ID"),
                    .string("--seconds N: required non-negative integer playback position in seconds"),
                    .string("--format toon|json: select output format"),
                ])),
                ("examples", .array([
                    .string("xyz-axi progress set <eid> --seconds 120"),
                    .string("xyz-axi progress set <eid> --seconds 0 --format json"),
                ])),
            ])
        default:
            return .object([
                ("usage", .string("xyz-axi progress set <eid> --seconds <N> [options]")),
                ("description", .string("Update Xiaoyuzhou episode playback progress")),
                ("options", .array([
                    .string("set <eid> --seconds N: upload non-negative playback progress in seconds"),
                    .string("--format toon|json: select output format"),
                ])),
                ("examples", .array([
                    .string("xyz-axi progress set --help"),
                ])),
            ])
        }
    }

    static func run(
        remaining: [String],
        format: Format,
        dependencies: AuthServiceDependencies
    ) async -> Result {
        let args = Array(remaining.dropFirst())
        if args.contains("--help") || args.contains("-h") {
            let validHelp = args == ["--help"] || args == ["-h"]
                || (args.count == 2 && args[0] == "set" && (args[1] == "--help" || args[1] == "-h"))
            guard validHelp else {
                return AccountCommandSupport.validationError(
                    "Invalid help arguments",
                    helpCommand: "xyz-axi progress --help",
                    format: format
                )
            }
            let sub = args.count == 2 ? args[0] : nil
            return Result(output: Renderer.render(helpValue(subcommand: sub), format: format), exitCode: 0)
        }

        let request: (eid: String, seconds: Int)
        do {
            request = try parseSetArgs(args)
        } catch let err as AccountCommandSupport.Failure {
            if case .invalid(let msg) = err {
                return AccountCommandSupport.validationError(msg, helpCommand: "xyz-axi progress set --help", format: format)
            }
            return AccountCommandSupport.validationError("Invalid progress arguments", helpCommand: "xyz-axi progress set --help", format: format)
        } catch {
            return AccountCommandSupport.validationError("Invalid progress arguments", helpCommand: "xyz-axi progress set --help", format: format)
        }

        do {
            let (_, client) = try AccountCommandSupport.makeAccountClient(dependencies: dependencies)
            let meta = try await AccountCommandSupport.fetchSingleEpisode(client: client, eid: request.eid)
            guard let pid = AccountCommandSupport.trimmedNonEmpty(meta.pid) else {
                throw ExporterError.invalidResponseShape(operation: XYZAXIOperation.episodeGet.rawValue)
            }
            let playedAt = isoTimestamp(dependencies.clock())
            _ = try await client.performAuthenticatedRequest(
                operation: .playbackProgressUpdate,
                payload: [
                    "data": .array([
                        .object([
                            "pid": .string(pid),
                            "eid": .string(request.eid),
                            "progress": .integer(request.seconds),
                            "playedAt": .string(playedAt),
                        ])
                    ])
                ]
            )
            let value: Value = .object([
                ("action", .string("set")),
                ("eid", .string(request.eid)),
                ("status", .string("updated")),
                ("progress_seconds", .integer(request.seconds)),
                ("played_at", .string(playedAt)),
                ("duration_seconds", meta.durationSeconds.map(Value.integer) ?? .null),
            ])
            return Result(output: Renderer.render(value, format: format), exitCode: 0)
        } catch {
            return AccountCommandSupport.errorResult(
                error,
                helpCommand: "xyz-axi progress set --help",
                format: format
            )
        }
    }

    private static func parseSetArgs(_ args: [String]) throws -> (eid: String, seconds: Int) {
        guard let sub = args.first, sub == "set" else {
            throw AccountCommandSupport.Failure.invalid("Unknown progress subcommand")
        }
        var rawEid: String?
        var rawSeconds: String?
        var i = 1
        while i < args.count {
            let token = args[i]
            if token == "--seconds" {
                guard rawSeconds == nil, i + 1 < args.count else {
                    throw AccountCommandSupport.Failure.invalid("Invalid --seconds option")
                }
                rawSeconds = args[i + 1]
                i += 2
            } else if token.hasPrefix("-") {
                throw AccountCommandSupport.Failure.invalid("Unknown option")
            } else {
                guard rawEid == nil else {
                    throw AccountCommandSupport.Failure.invalid("Expected a single episode id")
                }
                rawEid = token
                i += 1
            }
        }
        guard let rawEid else {
            throw AccountCommandSupport.Failure.invalid("Missing episode id")
        }
        guard let rawSeconds else {
            throw AccountCommandSupport.Failure.invalid("Missing required --seconds")
        }
        let eid = try AccountCommandSupport.validateEpisodeID(rawEid)
        let seconds = try AccountCommandSupport.parseNonNegativeStrictInt(rawSeconds, flag: "--seconds")
        return (eid, seconds)
    }
}
