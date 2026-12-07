import Foundation

public struct ExportExecutionResult: Sendable {
    public let document: ExportDocument?
    public let shouldWriteDocument: Bool
    public let terminalError: ExporterError?
}

public final class ExportEngine: Sendable {
    public static let defaultMaxPages = 20
    public static let hardMaxPages = 100
    public static let progressBatchSize = 20
    public static let schemaVersion = "1.0.0"

    private let client: XiaoyuzhouClient
    private let clock: @Sendable () -> Date

    public init(
        client: XiaoyuzhouClient,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.client = client
        self.clock = clock
    }

    public func runExport(maxPages: Int = ExportEngine.defaultMaxPages) async -> ExportExecutionResult {
        guard (1...Self.hardMaxPages).contains(maxPages) else {
            return ExportExecutionResult(
                document: nil,
                shouldWriteDocument: false,
                terminalError: .invalidArguments("max-pages must be between 1 and \(Self.hardMaxPages)")
            )
        }

        var credentials: StoredCredentials
        do {
            credentials = try client.loadCredentials()
        } catch let err as ExporterError {
            return ExportExecutionResult(document: nil, shouldWriteDocument: false, terminalError: err)
        } catch {
            return ExportExecutionResult(
                document: nil,
                shouldWriteDocument: false,
                terminalError: .credentialUnreadable(reason: "unexpected_load_error", status: nil)
            )
        }

        var incompleteReasons: [String] = []

        // 1. Subscriptions (object cursor { skip })
        let subResult = await fetchPaginatedSource(
            operation: .subscriptions,
            sourceName: "subscriptions",
            maxPages: maxPages,
            credentials: &credentials,
            basePayload: [
                "limit": "20",
                "sortOrder": "desc",
                "sortBy": "subscribedAt",
            ],
            parseCursor: { try ResponseParsers.parseSubscriptionCursor($0, source: "subscriptions") },
            parseRow: { entry, _ in try ResponseParsers.parseSubscription(entry, source: "subscriptions") }
        )
        if let err = subResult.summary.error {
            incompleteReasons.append("subscriptions:\(err.code)")
        }

        // 2. Favorite episodes (single-request only; boundary unknown; do not guess cursor)
        let favEpResult = await fetchSingleRequestSource(
            operation: .favoriteEpisodes,
            sourceName: "favorite_episodes",
            credentials: &credentials,
            parseRow: { entry in try ResponseParsers.parseFavoriteEpisode(entry, source: "favorite_episodes") }
        )
        if let err = favEpResult.summary.error {
            incompleteReasons.append("favorite_episodes:\(err.code)")
        }

        // 3. Favorite comments (string cursor)
        let favCommentResult = await fetchPaginatedSource(
            operation: .favoriteComments,
            sourceName: "favorite_comments",
            maxPages: maxPages,
            credentials: &credentials,
            basePayload: [:],
            parseCursor: { try ResponseParsers.parseStringCursor($0, source: "favorite_comments") },
            parseRow: { entry, _ in try ResponseParsers.parseFavoriteComment(entry, source: "favorite_comments") }
        )
        if let err = favCommentResult.summary.error {
            incompleteReasons.append("favorite_comments:\(err.code)")
        }

        // 4. Play history (string cursor, preserve source order and duplicate markers)
        var episodeOccurrences: [String: Int] = [:]
        let historyResult = await fetchPaginatedSource(
            operation: .playHistory,
            sourceName: "play_history",
            maxPages: maxPages,
            credentials: &credentials,
            basePayload: [:],
            parseCursor: { try ResponseParsers.parseStringCursor($0, source: "play_history") },
            parseRow: { entry, idx in
                try ResponseParsers.parsePlayHistoryEntry(
                    entry,
                    sourceIndex: idx,
                    episodeOccurrences: &episodeOccurrences,
                    source: "play_history"
                )
            }
        )
        if let err = historyResult.summary.error {
            incompleteReasons.append("play_history:\(err.code)")
        }

        // 5. Episode progress (only deduplicated eids from fetched history, batches <= 20)
        let progressFetch: (rows: [EpisodeProgressRecord], summary: ProgressSourceSummary)
        if historyResult.rows.isEmpty && historyResult.summary.error != nil {
            progressFetch = (
                [],
                ProgressSourceSummary(
                    batchSize: Self.progressBatchSize,
                    requestsAttempted: 0,
                    requestsSucceeded: 0,
                    requestedEpisodeCount: 0,
                    returnedValidCount: 0,
                    notReturnedCount: 0,
                    unverifiedCount: 0,
                    rejectedAnomalyCount: 0,
                    hasMore: nil,
                    hasMoreState: .unknown,
                    stopReason: .notRequested,
                    anomalies: [],
                    error: nil
                )
            )
        } else {
            progressFetch = await fetchProgressForHistory(
                historyResult.rows,
                credentials: &credentials
            )
        }
        if let err = progressFetch.summary.error {
            incompleteReasons.append("episode_progress:\(err.code)")
        }
        if !progressFetch.summary.anomalies.isEmpty {
            incompleteReasons.append("episode_progress:integrity_anomalies")
        }

        let anyPageSucceeded =
            subResult.summary.pagesSucceeded > 0
            || favEpResult.summary.pagesSucceeded > 0
            || favCommentResult.summary.pagesSucceeded > 0
            || historyResult.summary.pagesSucceeded > 0

        if !anyPageSucceeded, let firstError = subResult.rawError
            ?? favEpResult.rawError
            ?? favCommentResult.rawError
            ?? historyResult.rawError
        {
            return ExportExecutionResult(
                document: nil,
                shouldWriteDocument: false,
                terminalError: firstError
            )
        }

        let isIncomplete = !incompleteReasons.isEmpty
        let document = ExportDocument(
            schemaVersion: Self.schemaVersion,
            exportedAt: isoTimestamp(clock()),
            exporter: ExporterInfo(
                name: "xiaoyuzhou-exporter",
                version: "1.0.0",
                format: "json",
                readOnly: true,
                fullBackupClaimed: false
            ),
            status: ExportStatus(
                complete: !isIncomplete,
                incomplete: isIncomplete,
                incompleteReasons: incompleteReasons
            ),
            metadata: ExportMetadata(
                maxPagesPerSource: maxPages,
                progressBatchSize: Self.progressBatchSize,
                sources: ExportSourcesMetadata(
                    subscriptions: subResult.summary,
                    favoriteEpisodes: favEpResult.summary,
                    favoriteComments: favCommentResult.summary,
                    playHistory: historyResult.summary,
                    episodeProgress: progressFetch.summary
                )
            ),
            records: ExportRecords(
                subscriptions: subResult.rows,
                favoriteEpisodes: favEpResult.rows,
                favoriteComments: favCommentResult.rows,
                playHistory: historyResult.rows,
                episodeProgress: progressFetch.rows
            )
        )

        let terminalError: ExporterError? = isIncomplete ? .partialFailure(incompleteReasons: incompleteReasons) : nil
        return ExportExecutionResult(
            document: document,
            shouldWriteDocument: true,
            terminalError: terminalError
        )
    }

    // MARK: - Shared Source Fetchers

    private struct SourceFetchResult<T> {
        let rows: [T]
        let summary: SourceSummary
        let rawError: ExporterError?
    }

    private func fetchPaginatedSource<T>(
        operation: AllowedOperation,
        sourceName: String,
        maxPages: Int,
        credentials: inout StoredCredentials,
        basePayload: [String: Any],
        parseCursor: (JSONValue?) throws -> CursorToken?,
        parseRow: (JSONValue, Int) throws -> T
    ) async -> SourceFetchResult<T> {
        var rows: [T] = []
        var pagesSucceeded = 0
        var currentCursor: CursorToken?
        var seenCursors: Set<String> = []

        for pageNumber in 1...maxPages {
            var payload = basePayload
            if let currentCursor {
                payload["loadMoreKey"] = currentCursor.requestParameterValue
            }

            let root: JSONValue
            do {
                root = try await client.performRead(
                    operation: operation,
                    payload: payload,
                    credentials: &credentials
                )
            } catch let err as ExporterError {
                return SourceFetchResult(
                    rows: rows,
                    summary: SourceSummary(
                        pagesSucceeded: pagesSucceeded,
                        rowCount: rows.count,
                        hasMore: nil,
                        hasMoreState: .unknown,
                        stopReason: .requestFailed,
                        error: err.sanitized()
                    ),
                    rawError: err
                )
            } catch {
                let err = ExporterError.transportFailure(operation: sourceName, detail: "unexpected_error")
                return SourceFetchResult(
                    rows: rows,
                    summary: SourceSummary(
                        pagesSucceeded: pagesSucceeded,
                        rowCount: rows.count,
                        hasMore: nil,
                        hasMoreState: .unknown,
                        stopReason: .requestFailed,
                        error: err.sanitized()
                    ),
                    rawError: err
                )
            }

            let page: PaginatedPage
            let nextCursor: CursorToken?
            var parsedPageRows: [T] = []
            do {
                page = try ResponseParsers.parsePaginatedEnvelope(root, source: sourceName)
                nextCursor = try parseCursor(page.rawCursor)
                for entry in page.entries {
                    let rowIndex = rows.count + parsedPageRows.count + 1
                    parsedPageRows.append(try parseRow(entry, rowIndex))
                }
            } catch let err as ExporterError {
                let stopReason: StopReason = err.code == ExporterError.cursorAnomaly(source: sourceName, reason: "").code
                    ? .cursorAnomaly
                    : .shapeAnomaly
                return SourceFetchResult(
                    rows: rows,
                    summary: SourceSummary(
                        pagesSucceeded: pagesSucceeded,
                        rowCount: rows.count,
                        hasMore: nil,
                        hasMoreState: .unknown,
                        stopReason: stopReason,
                        error: err.sanitized()
                    ),
                    rawError: err
                )
            } catch {
                let err = ExporterError.invalidResponseShape(operation: sourceName)
                return SourceFetchResult(
                    rows: rows,
                    summary: SourceSummary(
                        pagesSucceeded: pagesSucceeded,
                        rowCount: rows.count,
                        hasMore: nil,
                        hasMoreState: .unknown,
                        stopReason: .shapeAnomaly,
                        error: err.sanitized()
                    ),
                    rawError: err
                )
            }

            rows.append(contentsOf: parsedPageRows)
            pagesSucceeded += 1

            guard let next = nextCursor else {
                return SourceFetchResult(
                    rows: rows,
                    summary: SourceSummary(
                        pagesSucceeded: pagesSucceeded,
                        rowCount: rows.count,
                        hasMore: false,
                        hasMoreState: .exhausted,
                        stopReason: .exhausted,
                        error: nil
                    ),
                    rawError: nil
                )
            }

            if parsedPageRows.isEmpty {
                let err = ExporterError.cursorAnomaly(source: sourceName, reason: "empty_page_with_continuation_cursor")
                return SourceFetchResult(
                    rows: rows,
                    summary: SourceSummary(
                        pagesSucceeded: pagesSucceeded,
                        rowCount: rows.count,
                        hasMore: nil,
                        hasMoreState: .unknown,
                        stopReason: .cursorAnomaly,
                        error: err.sanitized()
                    ),
                    rawError: err
                )
            }

            let cursorKey = next.canonicalKey
            if currentCursor?.canonicalKey == cursorKey || seenCursors.contains(cursorKey) {
                let err = ExporterError.cursorAnomaly(source: sourceName, reason: "repeated_cursor")
                return SourceFetchResult(
                    rows: rows,
                    summary: SourceSummary(
                        pagesSucceeded: pagesSucceeded,
                        rowCount: rows.count,
                        hasMore: nil,
                        hasMoreState: .unknown,
                        stopReason: .cursorAnomaly,
                        error: err.sanitized()
                    ),
                    rawError: err
                )
            }

            if pageNumber == maxPages {
                return SourceFetchResult(
                    rows: rows,
                    summary: SourceSummary(
                        pagesSucceeded: pagesSucceeded,
                        rowCount: rows.count,
                        hasMore: true,
                        hasMoreState: .moreAvailable,
                        stopReason: .maxPagesReached,
                        error: nil
                    ),
                    rawError: nil
                )
            }

            seenCursors.insert(cursorKey)
            currentCursor = next
        }

        // Unreachable for 1...maxPages, kept for compiler exhaustiveness.
        return SourceFetchResult(
            rows: rows,
            summary: SourceSummary(
                pagesSucceeded: pagesSucceeded,
                rowCount: rows.count,
                hasMore: true,
                hasMoreState: .moreAvailable,
                stopReason: .maxPagesReached,
                error: nil
            ),
            rawError: nil
        )
    }

    private func fetchSingleRequestSource<T>(
        operation: AllowedOperation,
        sourceName: String,
        credentials: inout StoredCredentials,
        parseRow: (JSONValue) throws -> T
    ) async -> SourceFetchResult<T> {
        let root: JSONValue
        do {
            root = try await client.performRead(
                operation: operation,
                payload: [:],
                credentials: &credentials
            )
        } catch let err as ExporterError {
            return SourceFetchResult(
                rows: [],
                summary: SourceSummary(
                    pagesSucceeded: 0,
                    rowCount: 0,
                    hasMore: nil,
                    hasMoreState: .unknown,
                    stopReason: .requestFailed,
                    error: err.sanitized()
                ),
                rawError: err
            )
        } catch {
            let err = ExporterError.transportFailure(operation: sourceName, detail: "unexpected_error")
            return SourceFetchResult(
                rows: [],
                summary: SourceSummary(
                    pagesSucceeded: 0,
                    rowCount: 0,
                    hasMore: nil,
                    hasMoreState: .unknown,
                    stopReason: .requestFailed,
                    error: err.sanitized()
                ),
                rawError: err
            )
        }

        do {
            let page = try ResponseParsers.parsePaginatedEnvelope(root, source: sourceName)
            let rows = try page.entries.map(parseRow)
            // Single-request contract only: pagination boundary is unknown and never guessed.
            return SourceFetchResult(
                rows: rows,
                summary: SourceSummary(
                    pagesSucceeded: 1,
                    rowCount: rows.count,
                    hasMore: nil,
                    hasMoreState: .unknown,
                    stopReason: .singleRequestBoundaryUnknown,
                    error: nil
                ),
                rawError: nil
            )
        } catch let err as ExporterError {
            return SourceFetchResult(
                rows: [],
                summary: SourceSummary(
                    pagesSucceeded: 0,
                    rowCount: 0,
                    hasMore: nil,
                    hasMoreState: .unknown,
                    stopReason: .shapeAnomaly,
                    error: err.sanitized()
                ),
                rawError: err
            )
        } catch {
            let err = ExporterError.invalidResponseShape(operation: sourceName)
            return SourceFetchResult(
                rows: [],
                summary: SourceSummary(
                    pagesSucceeded: 0,
                    rowCount: 0,
                    hasMore: nil,
                    hasMoreState: .unknown,
                    stopReason: .shapeAnomaly,
                    error: err.sanitized()
                ),
                rawError: err
            )
        }
    }

    private func fetchProgressForHistory(
        _ history: [PlayHistoryRecord],
        credentials: inout StoredCredentials
    ) async -> (rows: [EpisodeProgressRecord], summary: ProgressSourceSummary) {
        var uniqueEpisodes: [(eid: String, expectedPid: String?)] = []
        var expectedPidByEid: [String: String?] = [:]
        var anomalies: [ProgressAnomaly] = []
        var conflictingHistoryEids: Set<String> = []

        for row in history {
            guard let rawEid = row.eid?.trimmingCharacters(in: .whitespacesAndNewlines), !rawEid.isEmpty else {
                continue
            }
            if let existing = expectedPidByEid[rawEid] {
                if let ePid = existing, let rowPid = row.pid, ePid != rowPid {
                    conflictingHistoryEids.insert(rawEid)
                    anomalies.append(ProgressAnomaly(
                        reason: "history_pid_conflict",
                        eid: rawEid,
                        detail: "multiple history rows for same eid disagreed on pid"
                    ))
                }
            } else {
                expectedPidByEid[rawEid] = row.pid
                uniqueEpisodes.append((rawEid, row.pid))
            }
        }

        // Exclude eids with conflicting history pids from batch lookup and mark anomaly.
        let queryable = uniqueEpisodes.filter { !conflictingHistoryEids.contains($0.eid) }
        var allRecords: [EpisodeProgressRecord] = conflictingHistoryEids.sorted().map { eid in
            EpisodeProgressRecord(
                eid: eid,
                pid: nil,
                recordStatus: .rejectedAnomaly,
                progressSeconds: nil,
                playedAt: nil,
                fieldStates: nil,
                anomalyReason: "history_pid_conflict"
            )
        }

        if queryable.isEmpty {
            let hasConflicts = !conflictingHistoryEids.isEmpty
            return (
                allRecords,
                ProgressSourceSummary(
                    batchSize: Self.progressBatchSize,
                    requestsAttempted: 0,
                    requestsSucceeded: 0,
                    requestedEpisodeCount: 0,
                    returnedValidCount: 0,
                    notReturnedCount: 0,
                    unverifiedCount: 0,
                    rejectedAnomalyCount: conflictingHistoryEids.count,
                    hasMore: false,
                    hasMoreState: .exhausted,
                    stopReason: hasConflicts ? .shapeAnomaly : .exhausted,
                    anomalies: anomalies,
                    error: nil
                )
            )
        }

        var requestsAttempted = 0
        var requestsSucceeded = 0
        var returnedValidCount = 0
        var notReturnedCount = 0
        var unverifiedCount = 0
        var seenAcrossBatches: Set<String> = []
        var lastError: ExporterError?

        var idx = 0
        while idx < queryable.count {
            let end = min(idx + Self.progressBatchSize, queryable.count)
            let batch = Array(queryable[idx..<end])
            idx = end

            requestsAttempted += 1
            do {
                let root = try await client.performRead(
                    operation: .episodeProgress,
                    payload: ["eids": batch.map(\.eid)],
                    credentials: &credentials
                )
                let outcome = try ResponseParsers.parseProgressBatch(
                    root,
                    requestedBatch: batch,
                    seenAcrossBatches: &seenAcrossBatches
                )
                requestsSucceeded += 1
                returnedValidCount += outcome.returnedValidCount
                notReturnedCount += outcome.notReturnedCount
                anomalies.append(contentsOf: outcome.anomalies)
                allRecords.append(contentsOf: outcome.records)
            } catch let err as ExporterError {
                lastError = err
                unverifiedCount += batch.count
                for item in batch {
                    allRecords.append(
                        EpisodeProgressRecord(
                            eid: item.eid,
                            pid: item.expectedPid,
                            recordStatus: .unverifiedRequestFailed,
                            progressSeconds: nil,
                            playedAt: nil,
                            fieldStates: nil,
                            anomalyReason: err.code
                        )
                    )
                }
            } catch {
                let err = ExporterError.transportFailure(
                    operation: AllowedOperation.episodeProgress.rawValue,
                    detail: "unexpected_error"
                )
                lastError = err
                unverifiedCount += batch.count
                for item in batch {
                    allRecords.append(
                        EpisodeProgressRecord(
                            eid: item.eid,
                            pid: item.expectedPid,
                            recordStatus: .unverifiedRequestFailed,
                            progressSeconds: nil,
                            playedAt: nil,
                            fieldStates: nil,
                            anomalyReason: err.code
                        )
                    )
                }
            }
        }

        let rejectedCount = allRecords.filter { $0.recordStatus == .rejectedAnomaly }.count
        let stopReason: StopReason
        if let lastError {
            stopReason = lastError.code == ExporterError.invalidResponseShape(operation: "").code
                ? .shapeAnomaly
                : .requestFailed
        } else {
            stopReason = .exhausted
        }

        return (
            allRecords,
            ProgressSourceSummary(
                batchSize: Self.progressBatchSize,
                requestsAttempted: requestsAttempted,
                requestsSucceeded: requestsSucceeded,
                requestedEpisodeCount: queryable.count,
                returnedValidCount: returnedValidCount,
                notReturnedCount: notReturnedCount,
                unverifiedCount: unverifiedCount,
                rejectedAnomalyCount: rejectedCount,
                hasMore: false,
                hasMoreState: .exhausted,
                stopReason: stopReason,
                anomalies: anomalies,
                error: lastError?.sanitized()
            )
        )
    }
}
