import Foundation

/// Field presence classification distinguishing real values (such as 0 or false)
/// from missing keys and explicit JSON null values.
public enum FieldState: String, Codable, Sendable, Equatable {
    case present
    case missing
    case explicitNull = "explicit_null"
}

/// Whether a source has additional pages beyond what was fetched.
public enum HasMoreState: String, Codable, Sendable, Equatable {
    case exhausted
    case moreAvailable = "more_available"
    case unknown
}

/// Reason why fetching stopped for a record source.
public enum StopReason: String, Codable, Sendable, Equatable {
    case exhausted
    case singleRequestBoundaryUnknown = "single_request_boundary_unknown"
    case maxPagesReached = "max_pages_reached"
    case cursorAnomaly = "cursor_anomaly"
    case shapeAnomaly = "shape_anomaly"
    case requestFailed = "request_failed"
    case notRequested = "not_requested"
}

/// Outcome of querying playback progress for a specific episode ID.
public enum ProgressRecordStatus: String, Codable, Sendable, Equatable {
    case returned
    case notReturned = "not_returned"
    case unverifiedRequestFailed = "unverified_request_failed"
    case rejectedAnomaly = "rejected_anomaly"
}

/// Credentials persisted in the local non-synchronizable macOS Keychain item.
/// Never stores phone numbers or SMS verification codes.
public struct StoredCredentials: Codable, Sendable, Equatable {
    public let accessToken: String
    public let refreshToken: String
    public let deviceId: String
    public let savedAt: String

    public init(
        accessToken: String,
        refreshToken: String,
        deviceId: String,
        savedAt: String
    ) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.deviceId = deviceId
        self.savedAt = savedAt
    }
}

public struct SubscriptionFieldStates: Codable, Sendable, Equatable {
    public let pid: FieldState
    public let title: FieldState
    public let author: FieldState
    public let starred: FieldState
}

public struct SubscriptionRecord: Codable, Sendable, Equatable {
    public let pid: String?
    public let title: String?
    public let author: String?
    public let starred: Bool?
    public let fieldStates: SubscriptionFieldStates

    enum CodingKeys: String, CodingKey {
        case pid, title, author, starred, fieldStates
    }

    /// Omit `starred` from JSON when not returned with a concrete boolean value.
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(pid, forKey: .pid)
        try container.encode(title, forKey: .title)
        try container.encode(author, forKey: .author)
        if let starred {
            try container.encode(starred, forKey: .starred)
        }
        try container.encode(fieldStates, forKey: .fieldStates)
    }
}

public struct FavoriteEpisodeFieldStates: Codable, Sendable, Equatable {
    public let eid: FieldState
    public let pid: FieldState
    public let title: FieldState
}

public struct FavoriteEpisodeRecord: Codable, Sendable, Equatable {
    public let eid: String?
    public let pid: String?
    public let title: String?
    public let fieldStates: FavoriteEpisodeFieldStates
}

public struct FavoriteCommentFieldStates: Codable, Sendable, Equatable {
    public let id: FieldState
    public let eid: FieldState
    public let collectedAt: FieldState
    public let text: FieldState
}

/// Collected comment record. Intentionally omits comment author profile details.
public struct FavoriteCommentRecord: Codable, Sendable, Equatable {
    public let id: String?
    public let eid: String?
    public let collectedAt: String?
    public let text: String?
    public let fieldStates: FavoriteCommentFieldStates
}

public struct PlayHistoryFieldStates: Codable, Sendable, Equatable {
    public let eid: FieldState
    public let pid: FieldState
    public let title: FieldState
    public let podcastTitle: FieldState
    public let durationSeconds: FieldState
    public let isFinished: FieldState
}

/// Play history row preserving upstream order and duplicate episode markers.
/// Does not substitute pubDate, pagination cursors, or latest playedAt as event timestamps.
public struct PlayHistoryRecord: Codable, Sendable, Equatable {
    public let sourceIndex: Int
    public let eid: String?
    public let pid: String?
    public let title: String?
    public let podcastTitle: String?
    public let durationSeconds: Int?
    public let isFinished: Bool?
    public let isDuplicateEpisode: Bool
    public let occurrenceIndex: Int
    public let fieldStates: PlayHistoryFieldStates
}

public struct EpisodeProgressFieldStates: Codable, Sendable, Equatable {
    public let progressSeconds: FieldState
    public let playedAt: FieldState
}

public struct EpisodeProgressRecord: Codable, Sendable, Equatable {
    public let eid: String
    public let pid: String?
    public let recordStatus: ProgressRecordStatus
    public let progressSeconds: Int?
    public let playedAt: String?
    public let fieldStates: EpisodeProgressFieldStates?
    public let anomalyReason: String?
}

public struct ProgressAnomaly: Codable, Sendable, Equatable {
    public let reason: String
    public let eid: String?
    public let detail: String
}

public struct SanitizedSourceError: Codable, Sendable, Equatable {
    public let operation: String
    public let code: String
    public let status: Int?
    public let message: String
}

public struct SourceSummary: Codable, Sendable, Equatable {
    public let pagesSucceeded: Int
    public let rowCount: Int
    public let hasMore: Bool?
    public let hasMoreState: HasMoreState
    public let stopReason: StopReason
    public let error: SanitizedSourceError?
}

public struct ProgressSourceSummary: Codable, Sendable, Equatable {
    public let batchSize: Int
    public let requestsAttempted: Int
    public let requestsSucceeded: Int
    public let requestedEpisodeCount: Int
    public let returnedValidCount: Int
    public let notReturnedCount: Int
    public let unverifiedCount: Int
    public let rejectedAnomalyCount: Int
    public let hasMore: Bool?
    public let hasMoreState: HasMoreState
    public let stopReason: StopReason
    public let anomalies: [ProgressAnomaly]
    public let error: SanitizedSourceError?
}

public struct ExporterInfo: Codable, Sendable, Equatable {
    public let name: String
    public let version: String
    public let format: String
    public let readOnly: Bool
    public let fullBackupClaimed: Bool
}

public struct ExportStatus: Codable, Sendable, Equatable {
    public let complete: Bool
    public let incomplete: Bool
    public let incompleteReasons: [String]
}

public struct ExportSourcesMetadata: Codable, Sendable, Equatable {
    public let subscriptions: SourceSummary
    public let favoriteEpisodes: SourceSummary
    public let favoriteComments: SourceSummary
    public let playHistory: SourceSummary
    public let episodeProgress: ProgressSourceSummary
}

public struct ExportMetadata: Codable, Sendable, Equatable {
    public let maxPagesPerSource: Int
    public let progressBatchSize: Int
    public let sources: ExportSourcesMetadata
}

public struct ExportRecords: Codable, Sendable, Equatable {
    public let subscriptions: [SubscriptionRecord]
    public let favoriteEpisodes: [FavoriteEpisodeRecord]
    public let favoriteComments: [FavoriteCommentRecord]
    public let playHistory: [PlayHistoryRecord]
    public let episodeProgress: [EpisodeProgressRecord]
}

public struct ExportDocument: Codable, Sendable, Equatable {
    public let schemaVersion: String
    public let exportedAt: String
    public let exporter: ExporterInfo
    public let status: ExportStatus
    public let metadata: ExportMetadata
    public let records: ExportRecords
}
