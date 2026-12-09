import Foundation

// This is an injected result contract, not a description of any HTTP endpoint or payload format.
public protocol QRLoginTransport: Sendable {
    func create() async throws -> QRLogin.Ticket
    func poll(sessionID: String) async throws -> QRLogin.Reply
    func webIdentity(accessToken: String) async throws -> String
    func listenerIdentity(accessToken: String) async throws -> String
}

public protocol QRLoginPresentation: Sendable {
    func show(payload: Data) throws
    func clear()
    func confirmReplacement() async -> Bool
}

public struct QRSessionSnapshot: Sendable {
    public let revision: String
    public let credentials: StoredCredentials?

    public init(revision: String, credentials: StoredCredentials?) {
        self.revision = revision
        self.credentials = credentials
    }
}

// Revisions must change on every replacement and logout, including when both snapshots are empty.
public protocol QRConditionalCredentialStore: Sendable {
    func snapshot() throws -> QRSessionSnapshot
    func commit(_ credentials: StoredCredentials, ifRevisionIs revision: String) throws -> Bool
}

public actor QRLogin {
    public struct Ticket: Sendable {
        public let sessionID: String
        public let payload: Data
        public let expiresIn: Duration
        public let minimumPollInterval: Duration

        public init(sessionID: String, payload: Data, expiresIn: Duration, minimumPollInterval: Duration) {
            self.sessionID = sessionID
            self.payload = payload
            self.expiresIn = expiresIn
            self.minimumPollInterval = minimumPollInterval
        }
    }

    public struct Reply: Sendable {
        public let sessionID: String
        public let state: State

        public init(sessionID: String, state: State) {
            self.sessionID = sessionID
            self.state = state
        }
    }

    public enum State: Sendable {
        case waiting, scanned, used, expired, cancelled, rateLimited, challenge, unknown
        case confirmed(access: [String], refresh: [String], deviceID: String)
    }

    public enum Failure: String, Error {
        case busy, expired, cancelled, invalidTicket, stale, unexpectedState, invalidSession
        case used, rateLimited, challenge, identityMismatch, replacementDeclined, credentialsChanged
    }

    private let transport: QRLoginTransport
    private let now: @Sendable () -> ContinuousClock.Instant
    private let sleep: @Sendable (ContinuousClock.Instant) async throws -> Void
    private let wallClock: @Sendable () -> Date
    private var active: UUID?

    public init(
        transport: QRLoginTransport,
        now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now },
        sleep: @escaping @Sendable (ContinuousClock.Instant) async throws -> Void = { try await ContinuousClock().sleep(until: $0) },
        wallClock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.transport = transport
        self.now = now
        self.sleep = sleep
        self.wallClock = wallClock
    }

    public func run(store: CredentialStore, presentation: QRLoginPresentation,
                    conditionalStore: (any QRConditionalCredentialStore)? = nil) async throws {
        guard active == nil else { throw Failure.busy }
        try Task.checkCancellation()
        let generation = UUID()
        active = generation
        defer { active = nil }

        let snapshot = try conditionalStore?.snapshot()
        let original: StoredCredentials?
        if let snapshot {
            original = snapshot.credentials
        } else {
            original = try store.load()
        }
        let start = now()
        let localDeadline = start.advanced(by: .seconds(120))
        try check(generation, deadline: localDeadline)
        let ticket = try await transport.create()
        try check(generation, deadline: localDeadline)
        guard !ticket.sessionID.isEmpty, !ticket.payload.isEmpty, ticket.expiresIn > .zero,
              ticket.minimumPollInterval > .zero else { throw Failure.invalidTicket }
        let deadline = start.advanced(by: min(ticket.expiresIn, .seconds(120)))
        try check(generation, deadline: deadline)
        defer { presentation.clear() }
        try presentation.show(payload: ticket.payload)

        while true {
            let next = min(now().advanced(by: min(ticket.minimumPollInterval, .seconds(120))), deadline)
            try check(generation, deadline: deadline)
            try await sleep(next)
            try check(generation, deadline: deadline)
            guard now() >= next else { throw Failure.unexpectedState }
            let reply = try await transport.poll(sessionID: ticket.sessionID)
            try check(generation, deadline: deadline)
            guard reply.sessionID == ticket.sessionID else { throw Failure.stale }
            switch reply.state {
            case .waiting, .scanned:
                continue
            case .used: throw Failure.used
            case .expired: throw Failure.expired
            case .cancelled: throw Failure.cancelled
            case .rateLimited: throw Failure.rateLimited
            case .challenge: throw Failure.challenge
            case .unknown: throw Failure.unexpectedState
            case .confirmed(let access, let refresh, let deviceID):
                guard let tokens = SessionTokens(access: access, refresh: refresh),
                      !deviceID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw Failure.invalidSession
                }
                let webIdentity = try await transport.webIdentity(accessToken: tokens.access)
                try check(generation, deadline: deadline)
                guard !webIdentity.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw Failure.identityMismatch
                }
                let listenerIdentity = try await transport.listenerIdentity(accessToken: tokens.access)
                try check(generation, deadline: deadline)
                guard webIdentity == listenerIdentity else { throw Failure.identityMismatch }
                if original != nil {
                    let confirmed = await presentation.confirmReplacement()
                    try check(generation, deadline: deadline)
                    guard confirmed else { throw Failure.replacementDeclined }
                }
                let credentials = tokens.credentials(deviceID: deviceID, clock: wallClock)
                try check(generation, deadline: deadline)
                if let conditionalStore, let snapshot {
                    guard try conditionalStore.commit(credentials, ifRevisionIs: snapshot.revision) else {
                        throw Failure.credentialsChanged
                    }
                } else {
                    guard try store.load() == original else { throw Failure.credentialsChanged }
                    try check(generation, deadline: deadline)
                    try store.save(credentials)
                }
                return
            }
        }
    }

    private func check(_ generation: UUID, deadline: ContinuousClock.Instant) throws {
        try Task.checkCancellation()
        guard active == generation else { throw Failure.stale }
        guard now() < deadline else { throw Failure.expired }
    }
}
