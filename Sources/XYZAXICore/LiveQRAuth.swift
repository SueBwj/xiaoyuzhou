import Foundation
import XiaoyuzhouExporterCore

/// Live `QRLoginTransport` backed by `web-api.xiaoyuzhoufm.com` for QR ticket creation/polling/web identity
/// and `api.xiaoyuzhoufm.com/v1/profile/get` for App listener identity cross-verification.
public final class LiveQRAuthTransport: QRLoginTransport, @unchecked Sendable {
    public static let midwayAppID = "v6worU4NnWyL"
    public static let webBrowserUserAgent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"

    private let transport: XYZAXITransport
    private let pendingDeviceID: String
    private let clock: @Sendable () -> Date

    public init(
        transport: XYZAXITransport = XYZAXIURLSessionTransport(),
        existingDeviceId: String? = nil,
        deviceIdGenerator: @Sendable () -> String = { UUID().uuidString },
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.transport = transport
        let trimmedExisting = existingDeviceId?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmedExisting, !trimmedExisting.isEmpty {
            self.pendingDeviceID = trimmedExisting
        } else {
            self.pendingDeviceID = deviceIdGenerator()
        }
        self.clock = clock
    }

    public func create() async throws -> QRLogin.Ticket {
        let body = try JSONSerialization.data(withJSONObject: ["clientId": "xyz-web"], options: [])
        let response = try await transport.send(
            operation: .qrCreate,
            headers: Self.webAuthHeaders(),
            body: body
        )
        if response.statusCode == 429 {
            throw QRLogin.Failure.rateLimited
        }
        if XYZAXIAccountClient.detectForbiddenOrChallenge(response, operation: .qrCreate) != nil {
            throw QRLogin.Failure.challenge
        }
        guard (200...299).contains(response.statusCode),
              let root = (try? JSONValue.parse(data: response.body))?.objectValue else {
            throw QRLogin.Failure.invalidTicket
        }
        let payloadObj = root["data"]?.objectValue ?? root
        guard let sessionID = XYZAXIAccountClient.nonEmpty(
            payloadObj["id"]?.stringValue ?? payloadObj["sessionId"]?.stringValue
        ) else {
            throw QRLogin.Failure.invalidTicket
        }
        let rawURL = XYZAXIAccountClient.nonEmpty(
            payloadObj["url"]?.stringValue ?? payloadObj["qrUrl"]?.stringValue
        ) ?? "https://h5.xiaoyuzhoufm.com/oauth?qrcode_id=\(sessionID)"
        guard let parsedURL = URL(string: rawURL),
              parsedURL.scheme?.lowercased() == "https",
              parsedURL.host != nil else {
            throw QRLogin.Failure.invalidTicket
        }

        let ttl = payloadObj["expiresInSeconds"]?.intValue
            ?? payloadObj["expiresIn"]?.intValue
            ?? 120
        let pollSec = payloadObj["pollIntervalSeconds"]?.intValue ?? 2
        guard ttl > 0, pollSec > 0 else {
            throw QRLogin.Failure.invalidTicket
        }

        return QRLogin.Ticket(
            sessionID: sessionID,
            payload: Data(rawURL.utf8),
            expiresIn: .seconds(min(ttl, 120)),
            minimumPollInterval: .seconds(min(pollSec, 10))
        )
    }

    public func poll(sessionID: String) async throws -> QRLogin.Reply {
        let body = try JSONSerialization.data(withJSONObject: ["id": sessionID], options: [])
        let response = try await transport.send(
            operation: .qrPoll,
            headers: Self.webAuthHeaders(),
            body: body
        )
        if response.statusCode == 429 {
            return QRLogin.Reply(sessionID: sessionID, state: .rateLimited)
        }
        if XYZAXIAccountClient.detectForbiddenOrChallenge(response, operation: .qrPoll) != nil {
            return QRLogin.Reply(sessionID: sessionID, state: .challenge)
        }
        if response.statusCode == 400 || response.statusCode == 401 {
            return QRLogin.Reply(sessionID: sessionID, state: .expired)
        }
        guard (200...299).contains(response.statusCode),
              let root = (try? JSONValue.parse(data: response.body))?.objectValue else {
            return QRLogin.Reply(sessionID: sessionID, state: .unknown)
        }
        let payloadObj = root["data"]?.objectValue ?? root
        let replySessionID = XYZAXIAccountClient.nonEmpty(
            payloadObj["id"]?.stringValue ?? payloadObj["sessionId"]?.stringValue
        ) ?? sessionID
        let status = (payloadObj["status"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines).uppercased()

        let state: QRLogin.State
        switch status {
        case "WAITING", "WAITTING":
            state = .waiting
        case "SCANNED":
            state = .scanned
        case "EXPIRED":
            state = .expired
        case "CANCELLED", "CANCELED":
            state = .cancelled
        case "USED", "CONFIRMED":
            let accessCandidates = XYZAXIAccountClient.collectTokenCandidates(
                headerName: "x-jike-access-token",
                response: response,
                object: root
            )
            let refreshCandidates = XYZAXIAccountClient.collectTokenCandidates(
                headerName: "x-jike-refresh-token",
                response: response,
                object: root
            )
            if status == "USED" && accessCandidates.isEmpty && refreshCandidates.isEmpty {
                state = .used
            } else {
                state = .confirmed(
                    access: accessCandidates,
                    refresh: refreshCandidates,
                    deviceID: pendingDeviceID
                )
            }
        default:
            state = .unknown
        }
        return QRLogin.Reply(sessionID: replySessionID, state: state)
    }

    public func webIdentity(accessToken: String) async throws -> String {
        let response = try await transport.send(
            operation: .webGetMe,
            headers: [
                "Accept": "application/json",
                "User-Agent": Self.webBrowserUserAgent,
                "Origin": "https://www.xiaoyuzhoufm.com",
                "Referer": "https://www.xiaoyuzhoufm.com/",
                "x-jike-access-token": accessToken,
            ],
            body: nil
        )
        if response.statusCode == 429 {
            throw QRLogin.Failure.rateLimited
        }
        if XYZAXIAccountClient.detectForbiddenOrChallenge(response, operation: .webGetMe) != nil {
            throw QRLogin.Failure.challenge
        }
        guard (200...299).contains(response.statusCode),
              let root = (try? JSONValue.parse(data: response.body))?.objectValue,
              let uid = extractUID(from: root) else {
            throw QRLogin.Failure.identityMismatch
        }
        return uid
    }

    public func listenerIdentity(accessToken: String) async throws -> String {
        let ephemeralCreds = StoredCredentials(
            accessToken: accessToken,
            refreshToken: "unused-for-identity-check",
            deviceId: pendingDeviceID,
            savedAt: isoTimestamp(clock())
        )
        let response = try await transport.send(
            operation: .profileGet,
            headers: XYZAXIAccountClient.appHeaders(credentials: ephemeralCreds, clock: clock),
            body: nil
        )
        if response.statusCode == 429 {
            throw QRLogin.Failure.rateLimited
        }
        if XYZAXIAccountClient.detectForbiddenOrChallenge(response, operation: .profileGet) != nil {
            throw QRLogin.Failure.challenge
        }
        guard (200...299).contains(response.statusCode),
              let root = (try? JSONValue.parse(data: response.body))?.objectValue,
              let uid = extractUID(from: root) else {
            throw QRLogin.Failure.identityMismatch
        }
        return uid
    }

    private func extractUID(from root: [String: JSONValue]) -> String? {
        XYZAXIAccountClient.nonEmpty(
            root["data"]?.objectValue?["uid"]?.stringValue
                ?? root["data"]?.objectValue?["user"]?.objectValue?["uid"]?.stringValue
                ?? root["uid"]?.stringValue
        )
    }

    static func webAuthHeaders() -> [String: String] {
        [
            "Content-Type": "application/json;charset=UTF-8",
            "Accept": "application/json, text/plain, */*",
            "User-Agent": webBrowserUserAgent,
            "Origin": "https://accounts.xiaoyuzhoufm.com",
            "Referer": "https://accounts.xiaoyuzhoufm.com/",
            "x-midway-app-id": midwayAppID,
        ]
    }
}

/// Terminal QR display and replacement confirmation on stderr/stdin, keeping stdout
/// strictly reserved for structured TOON/JSON results.
public final class LiveQRPresentation: QRLoginPresentation, @unchecked Sendable {
    private let io: TerminalIO
    private let lock = NSLock()
    private var displayed = false

    public init(io: TerminalIO) {
        self.io = io
    }

    public func show(payload: Data) throws {
        guard let urlText = String(data: payload, encoding: .utf8),
              !urlText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw QRLogin.Failure.invalidTicket
        }
        let rendered = try TerminalQR.renderTerminal(urlText)
        lock.withLock { displayed = true }
        io.writeStderr("\nScan this QR code with the Xiaoyuzhou app and confirm login (waiting up to 120s):\n\n")
        io.writeStderr(rendered)
        io.writeStderr("\nQR URL: \(urlText)\n")
    }

    public func clear() {
        let shouldFinishLine = lock.withLock {
            let was = displayed
            displayed = false
            return was
        }
        if shouldFinishLine {
            io.writeStderr("QR login prompt closed.\n")
        }
    }

    public func confirmReplacement() async -> Bool {
        guard let line = io.readVisibleLine(prompt: "Existing session found in Keychain. Replace it? [y/N]: ") else {
            return false
        }
        let normalized = line.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normalized == "y" || normalized == "yes"
    }
}
