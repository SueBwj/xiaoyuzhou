import Foundation
import XiaoyuzhouExporterCore

enum StatsCommands {
    static let defaultFields = [
        "source",
        "total_played_seconds",
        "total_played_formatted",
        "total_played_status",
    ]
    static let allowedFields = [
        "source",
        "total_played_seconds",
        "total_played_formatted",
        "total_played_status",
        "subscription_count",
        "following_count",
        "follower_count",
        "uid_present",
    ]

    struct Snapshot: Sendable {
        let totalPlayedSeconds: Int?
        let totalPlayedStatus: String
        let totalPlayedFormatted: String?
        let subscriptionCount: Int?
        let followingCount: Int?
        let followerCount: Int?
        let isValidTotalPlayed: Bool
    }

    static func helpValue() -> Value {
        .object([
            ("usage", .string("xyz-axi stats [--fields ...] [--format toon|json]")),
            ("description", .string("Read account listening statistics via /v1/profile/get and /v1/user-stats/get")),
            ("options", .array([
                .string("--fields LIST: comma-separated fields (default: source,total_played_seconds,total_played_formatted,total_played_status; also subscription_count,following_count,follower_count,uid_present)"),
                .string("--format toon|json: select output format"),
            ])),
            ("examples", .array([
                .string("xyz-axi stats"),
                .string("xyz-axi stats --format json"),
                .string("xyz-axi stats --fields total_played_seconds,total_played_formatted,subscription_count"),
            ])),
        ])
    }

    static func run(
        remaining: [String],
        format: Format,
        dependencies: AuthServiceDependencies
    ) async -> Result {
        let args = Array(remaining.dropFirst())
        if args.contains("--help") || args.contains("-h") {
            guard args == ["--help"] || args == ["-h"] else {
                return AccountCommandSupport.validationError(
                    "Invalid help arguments",
                    helpCommand: "xyz-axi stats --help",
                    format: format
                )
            }
            return Result(output: Renderer.render(helpValue(), format: format), exitCode: 0)
        }

        let fields: [String]
        do {
            fields = try parseArgs(args)
        } catch let err as AccountCommandSupport.Failure {
            if case .invalid(let msg) = err {
                return AccountCommandSupport.validationError(msg, helpCommand: "xyz-axi stats --help", format: format)
            }
            return AccountCommandSupport.validationError("Invalid stats arguments", helpCommand: "xyz-axi stats --help", format: format)
        } catch {
            return AccountCommandSupport.validationError("Invalid stats arguments", helpCommand: "xyz-axi stats --help", format: format)
        }

        do {
            let (_, client) = try AccountCommandSupport.makeAccountClient(dependencies: dependencies)
            let snapshot = try await fetchStats(client: client)
            let values: [String: Value] = [
                "source": .string("account"),
                "total_played_seconds": snapshot.totalPlayedSeconds.map(Value.integer) ?? .null,
                "total_played_formatted": snapshot.totalPlayedFormatted.map(Value.string) ?? .null,
                "total_played_status": .string(snapshot.totalPlayedStatus),
                "subscription_count": snapshot.subscriptionCount.map(Value.integer) ?? .null,
                "following_count": snapshot.followingCount.map(Value.integer) ?? .null,
                "follower_count": snapshot.followerCount.map(Value.integer) ?? .null,
                "uid_present": .bool(true),
            ]
            let selected = Value.object(fields.map { ($0, values[$0]!) })
            return Result(
                output: Renderer.render(selected, format: format),
                exitCode: snapshot.isValidTotalPlayed ? 0 : 1
            )
        } catch {
            return AccountCommandSupport.errorResult(
                error,
                helpCommand: "xyz-axi stats --help",
                format: format
            )
        }
    }

    private static func parseArgs(_ args: [String]) throws -> [String] {
        var flags: [String: String] = [:]
        var i = 0
        while i < args.count {
            let flag = args[i]
            guard flag == "--fields",
                  flags[flag] == nil,
                  i + 1 < args.count,
                  !args[i + 1].isEmpty,
                  !args[i + 1].hasPrefix("--")
            else {
                throw AccountCommandSupport.Failure.invalid("Invalid option or missing value")
            }
            flags[flag] = args[i + 1]
            i += 2
        }
        return try AccountCommandSupport.parseFields(
            flags["--fields"],
            defaultFields: defaultFields,
            allowedFields: allowedFields
        )
    }

    static func fetchStats(client: XYZAXIAccountClient) async throws -> Snapshot {
        let profile = try await client.probeProfile()
        let (root, _) = try await client.performAuthenticatedRequest(
            operation: .userStatsGet,
            queryItems: [URLQueryItem(name: "uid", value: profile.uid)]
        )
        guard let dataObj = root.objectValue?["data"]?.objectValue else {
            throw ExporterError.invalidResponseShape(operation: XYZAXIOperation.userStatsGet.rawValue)
        }

        let playedField = FieldReader.nonNegativeInt("totalPlayedSeconds", in: dataObj)
        let totalPlayedSeconds: Int?
        let totalPlayedStatus: String
        let totalPlayedFormatted: String?
        let isValidTotalPlayed: Bool

        if !playedField.valid {
            totalPlayedSeconds = nil
            totalPlayedStatus = "invalid_value"
            totalPlayedFormatted = nil
            isValidTotalPlayed = false
        } else {
            switch playedField.state {
            case .present:
                let secs = playedField.value!
                totalPlayedSeconds = secs
                totalPlayedStatus = "present"
                totalPlayedFormatted = AccountCommandSupport.formatHoursMinutes(secs)
                isValidTotalPlayed = true
            case .missing:
                totalPlayedSeconds = nil
                totalPlayedStatus = "missing"
                totalPlayedFormatted = nil
                isValidTotalPlayed = true
            case .explicitNull:
                totalPlayedSeconds = nil
                totalPlayedStatus = "explicit_null"
                totalPlayedFormatted = nil
                isValidTotalPlayed = true
            }
        }

        let subField = FieldReader.nonNegativeInt("subscriptionCount", in: dataObj)
        let followingField = FieldReader.nonNegativeInt("followingCount", in: dataObj)
        let followerField = FieldReader.nonNegativeInt("followerCount", in: dataObj)

        return Snapshot(
            totalPlayedSeconds: totalPlayedSeconds,
            totalPlayedStatus: totalPlayedStatus,
            totalPlayedFormatted: totalPlayedFormatted,
            subscriptionCount: subField.valid && subField.state == .present ? subField.value : nil,
            followingCount: followingField.valid && followingField.state == .present ? followingField.value : nil,
            followerCount: followerField.valid && followerField.state == .present ? followerField.value : nil,
            isValidTotalPlayed: isValidTotalPlayed
        )
    }
}
