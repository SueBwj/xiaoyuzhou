import Foundation

/// Sanitized error type that exposes only operation names, error codes, and
/// redacted statuses — never tokens, phone numbers, SMS codes, raw headers,
/// raw upstream responses, or pagination cursors.
public enum ExporterError: Error, Sendable, Equatable, CustomStringConvertible {
    case invalidArguments(String)
    case disallowedRequest(operation: String, reason: String)
    case redirectRejected(operation: String, status: Int)
    case transportFailure(operation: String, detail: String)
    case invalidResponseShape(operation: String)
    case httpFailure(operation: String, status: Int)
    case serviceFailure(operation: String, serviceCode: Int)
    case smsVerificationFailure(reason: SMSVerificationFailureReason, status: Int, serviceCode: Int)
    case forbidden(operation: String, status: Int)
    case captchaOrChallenge(operation: String, status: Int)
    case smsSliderRequired
    case authExpired(operation: String)
    case refreshFailed(operation: String, status: Int?)
    case notLoggedIn
    case credentialUnreadable(reason: String, status: Int?)
    case credentialSaveFailed(status: Int)
    case destinationExists(path: String)
    case fileWriteFailed(detail: String)
    case cursorAnomaly(source: String, reason: String)
    case partialFailure(incompleteReasons: [String])
    case playlistConflict(attempts: Int)
    case mutationUnconfirmed(operation: String, reason: String)

    public enum SMSVerificationFailureReason: String, Sendable {
        case httpFailure = "http_failure"
        case serviceFailure = "service_failure"
        case forbidden = "forbidden"
        case challenge = "captcha_or_challenge"
    }

    public var code: String {
        switch self {
        case .invalidArguments: return "invalid_arguments"
        case .disallowedRequest: return "disallowed_request"
        case .redirectRejected: return "redirect_rejected"
        case .transportFailure: return "transport_failure"
        case .invalidResponseShape: return "invalid_response_shape"
        case .httpFailure: return "http_failure"
        case .serviceFailure: return "service_failure"
        case .smsVerificationFailure(let reason, _, _): return reason.rawValue
        case .forbidden: return "forbidden"
        case .captchaOrChallenge, .smsSliderRequired: return "captcha_or_challenge"
        case .authExpired: return "auth_expired"
        case .refreshFailed: return "refresh_failed"
        case .notLoggedIn: return "not_logged_in"
        case .credentialUnreadable: return "credential_unreadable"
        case .credentialSaveFailed: return "credential_save_failed"
        case .destinationExists: return "destination_exists"
        case .fileWriteFailed: return "file_write_failed"
        case .cursorAnomaly: return "cursor_anomaly"
        case .partialFailure: return "partial_failure"
        case .playlistConflict: return "playlist_conflict"
        case .mutationUnconfirmed: return "mutation_unconfirmed"
        }
    }

    public var operationName: String {
        switch self {
        case .invalidArguments: return "cli"
        case .disallowedRequest(let op, _): return op
        case .redirectRejected(let op, _): return op
        case .transportFailure(let op, _): return op
        case .invalidResponseShape(let op): return op
        case .httpFailure(let op, _): return op
        case .serviceFailure(let op, _): return op
        case .smsVerificationFailure: return AllowedOperation.loginWithSMS.rawValue
        case .forbidden(let op, _): return op
        case .captchaOrChallenge(let op, _): return op
        case .smsSliderRequired: return AllowedOperation.sendCode.rawValue
        case .authExpired(let op): return op
        case .refreshFailed(let op, _): return op
        case .notLoggedIn: return "credential_load"
        case .credentialUnreadable: return "credential_load"
        case .credentialSaveFailed: return "credential_save"
        case .destinationExists, .fileWriteFailed: return "export_write"
        case .cursorAnomaly(let source, _): return source
        case .partialFailure: return "export"
        case .playlistConflict: return "playlist.patch"
        case .mutationUnconfirmed(let op, _): return op
        }
    }

    public var httpStatus: Int? {
        switch self {
        case .redirectRejected(_, let status),
             .httpFailure(_, let status),
             .smsVerificationFailure(_, let status, _),
             .forbidden(_, let status),
             .captchaOrChallenge(_, let status):
            return status
        case .smsSliderRequired:
            return 400
        case .refreshFailed(_, let status),
             .credentialUnreadable(_, let status):
            return status
        case .credentialSaveFailed(let status):
            return status
        default:
            return nil
        }
    }

    public var description: String {
        switch self {
        case .invalidArguments(let msg):
            return "invalid_arguments: \(msg)"
        case .disallowedRequest(let op, let reason):
            return "\(op) blocked by network policy (\(reason))"
        case .redirectRejected(let op, let status):
            return "\(op) rejected redirect (HTTP \(status))"
        case .transportFailure(let op, let detail):
            return "\(op) transport failed (\(detail))"
        case .invalidResponseShape(let op):
            return "\(op) returned an unexpected response shape"
        case .httpFailure(let op, let status):
            return "\(op) failed with HTTP \(status)"
        case .serviceFailure(let op, let serviceCode):
            return "\(op) failed with service code \(serviceCode)"
        case .smsVerificationFailure(let reason, let status, let serviceCode):
            let diagnostic = "HTTP \(status), service code \(serviceCode)"
            switch reason {
            case .httpFailure, .serviceFailure:
                return "\(operationName) failed (\(diagnostic))"
            case .forbidden:
                return "\(operationName) stopped: forbidden (\(diagnostic)); run login explicitly if needed"
            case .challenge:
                return "\(operationName) stopped: verification challenge required (\(diagnostic))"
            }
        case .forbidden(let op, let status):
            return "\(op) stopped: forbidden (status \(status)); run login explicitly if needed"
        case .captchaOrChallenge(let op, let status):
            return "\(op) stopped: verification challenge required (status \(status))"
        case .smsSliderRequired:
            return "\(operationName) stopped: slider verification required (HTTP 400, code 1003)"
        case .authExpired(let op):
            return "\(op) stopped: access token expired and single refresh did not restore session; run login explicitly"
        case .refreshFailed(let op, let status):
            if let status {
                return "\(op) stopped: token refresh failed (status \(status)); run login explicitly"
            }
            return "\(op) stopped: token refresh failed; run login explicitly"
        case .notLoggedIn:
            return "not_logged_in: no credentials stored in local Keychain; run `login` first"
        case .credentialUnreadable(let reason, let status):
            if let status {
                return "credential_unreadable: failed to read Keychain item (\(reason), status \(status))"
            }
            return "credential_unreadable: failed to read Keychain item (\(reason))"
        case .credentialSaveFailed(let status):
            return "credential_save_failed: failed to save credentials to local Keychain (status \(status))"
        case .destinationExists(let path):
            return "destination_exists: refusing to overwrite existing file at \(path)"
        case .fileWriteFailed(let detail):
            return "file_write_failed: \(detail)"
        case .cursorAnomaly(let source, let reason):
            return "\(source) stopped due to pagination cursor anomaly (\(reason))"
        case .partialFailure(let reasons):
            return "partial_failure: export saved with incomplete state (\(reasons.joined(separator: ", ")))"
        case .playlistConflict(let attempts):
            return "playlist.patch stopped: queue revision changed concurrently after \(attempts) attempts"
        case .mutationUnconfirmed(let op, let reason):
            return "\(op) failed: mutation could not be verified (\(reason))"
        }
    }

    public func sanitized() -> SanitizedSourceError {
        SanitizedSourceError(
            operation: operationName,
            code: code,
            status: httpStatus,
            message: description
        )
    }
}
