import Foundation
import XiaoyuzhouExporterCore

enum HomeCommand {
    private static let maxRecentRows = 3

    static func run(
        format: Format,
        dependencies: AuthServiceDependencies
    ) async -> Result {
        let coordinator: KeychainSessionCoordinator
        do {
            coordinator = try AuthCommands.makeCoordinator(dependencies: dependencies)
        } catch let err as ExporterError {
            if case .invalidArguments(let msg) = err {
                return AccountCommandSupport.validationError(msg, helpCommand: "xyz-axi --help", format: format)
            }
            return AccountCommandSupport.errorResult(
                err,
                helpCommand: "xyz-axi --help",
                format: format,
                includeAuthenticated: true
            )
        } catch {
            return AccountCommandSupport.errorResult(
                ExporterError.credentialUnreadable(reason: "snapshot_failed", status: nil),
                helpCommand: "xyz-axi --help",
                format: format,
                includeAuthenticated: true
            )
        }

        let snapshot: KeychainSessionCoordinator.Snapshot
        do {
            snapshot = try coordinator.sessionSnapshot()
        } catch {
            return AccountCommandSupport.errorResult(
                error,
                helpCommand: "xyz-axi --help",
                format: format,
                includeAuthenticated: true
            )
        }

        guard snapshot.credentials != nil else {
            let value: Value = .object([
                ("bin", .string("xyz-axi")),
                ("status", .string("not_logged_in")),
                ("authenticated", .bool(false)),
                ("commands", .array([
                    .string("auth login"),
                    .string("history list --input <file>"),
                    .string("transcript view --input <file>"),
                ])),
                ("help", .array([
                    .string("Run `xyz-axi auth login` in a local interactive terminal"),
                    .string("Run `xyz-axi --help` for all commands"),
                ])),
            ])
            return Result(output: Renderer.render(value, format: format), exitCode: 0)
        }

        let client = XYZAXIAccountClient(
            transport: dependencies.transport,
            coordinator: coordinator,
            initialSession: snapshot,
            clock: dependencies.clock
        )

        enum DomainResult: Sendable {
            case history(Swift.Result<(rows: [Value], progressComplete: Bool), Error>)
            case stats(Swift.Result<StatsCommands.Snapshot, Error>)
            case queue(Swift.Result<Int, Error>)
        }

        let (historyOutcome, statsOutcome, queueOutcome) = await withTaskGroup(of: DomainResult.self) { group in
            group.addTask {
                do {
                    let (root, _) = try await client.performAuthenticatedRequest(
                        operation: .historyList,
                        payload: [:]
                    )
                    let page = try ResponseParsers.parsePaginatedEnvelope(
                        root,
                        source: XYZAXIOperation.historyList.rawValue
                    )
                    var occ: [String: Int] = [:]
                    let records = try page.entries.prefix(maxRecentRows).enumerated().map { idx, entry in
                        try ResponseParsers.parsePlayHistoryEntry(
                            entry,
                            sourceIndex: idx + 1,
                            episodeOccurrences: &occ,
                            source: XYZAXIOperation.historyList.rawValue
                        )
                    }
                    let progress = try await AccountCommandSupport.fetchPlaybackProgress(
                        client: client,
                        episodes: records.map { ($0.eid, $0.pid) }
                    )
                    let rows = records.map { record in
                        let key = record.eid?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        let resolved = key.isEmpty ? nil : progress.byEpisodeID[key]
                        return AccountHistoryCommands.buildHistoryRowValue(
                            record: record,
                            progress: resolved,
                            fields: AccountHistoryCommands.defaultFields
                        )
                    }
                    return .history(.success((rows: rows, progressComplete: progress.coverage == "complete")))
                } catch {
                    return .history(.failure(error))
                }
            }
            group.addTask {
                do {
                    return .stats(.success(try await StatsCommands.fetchStats(client: client)))
                } catch {
                    return .stats(.failure(error))
                }
            }
            group.addTask {
                do {
                    let pulled = try await QueueCommands.pullQueue(client: client, maxPages: 1)
                    return .queue(.success(pulled.episodeIDs.count))
                } catch {
                    return .queue(.failure(error))
                }
            }

            var h: Swift.Result<(rows: [Value], progressComplete: Bool), Error>?
            var s: Swift.Result<StatsCommands.Snapshot, Error>?
            var q: Swift.Result<Int, Error>?
            for await item in group {
                switch item {
                case .history(let res): h = res
                case .stats(let res): s = res
                case .queue(let res): q = res
                }
            }
            return (h!, s!, q!)
        }

        if let terminal = await client.latchedTerminalError {
            return AccountCommandSupport.errorResult(
                terminal,
                helpCommand: "xyz-axi auth status",
                format: format,
                includeAuthenticated: true
            )
        }

        var errors: [Error] = []
        var degraded = false
        let recentRows: [Value]?
        switch historyOutcome {
        case .success(let outcome):
            recentRows = outcome.rows
            if !outcome.progressComplete {
                degraded = true
            }
        case .failure(let err):
            recentRows = nil
            errors.append(err)
            degraded = true
        }

        let statsSnapshot: StatsCommands.Snapshot?
        switch statsOutcome {
        case .success(let snap):
            statsSnapshot = snap
            if !snap.isValidTotalPlayed {
                degraded = true
            }
        case .failure(let err):
            statsSnapshot = nil
            errors.append(err)
            degraded = true
        }

        let queueCount: Int?
        switch queueOutcome {
        case .success(let count): queueCount = count
        case .failure(let err):
            queueCount = nil
            errors.append(err)
            degraded = true
        }

        if recentRows == nil && statsSnapshot == nil && queueCount == nil, let firstErr = errors.first {
            return AccountCommandSupport.errorResult(
                firstErr,
                helpCommand: "xyz-axi auth status",
                format: format,
                includeAuthenticated: true
            )
        }

        let totalPlayedVal: Value = statsSnapshot?.totalPlayedSeconds.map(Value.integer) ?? .null
        let totalFormattedVal: Value = statsSnapshot?.totalPlayedFormatted.map(Value.string) ?? .null
        let queueCountVal: Value = queueCount.map(Value.integer) ?? .null
        let recentVal: Value = recentRows.map(Value.array) ?? .null

        var pairs: [(String, Value)] = [
            ("bin", .string("xyz-axi")),
            ("status", .string("authenticated")),
            ("authenticated", .bool(true)),
            ("total_played_seconds", totalPlayedVal),
            ("total_played_formatted", totalFormattedVal),
            ("queue_count", queueCountVal),
            ("recent_history", recentVal),
        ]
        if degraded {
            pairs.append(("degraded", .bool(true)))
        }
        pairs.append(("help", .array([
            .string("Run `xyz-axi history list` for listening history"),
            .string("Run `xyz-axi queue list` for playback queue"),
            .string("Run `xyz-axi stats` for listening stats"),
            .string("Run `xyz-axi --help` for all commands"),
        ])))

        return Result(output: Renderer.render(.object(pairs), format: format), exitCode: 0)
    }
}
