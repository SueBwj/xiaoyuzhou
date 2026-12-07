import Foundation
import Security

/// Abstraction over macOS Keychain SecItem operations so tests can verify
/// non-synchronizable attributes, atomic updates, unreadable payload handling,
/// and save failure behavior without touching the user's real keychain.
public protocol KeychainItemOperations: Sendable {
    func copyMatching(_ query: [String: Any]) -> (status: OSStatus, result: AnyObject?)
    func add(_ attributes: [String: Any]) -> OSStatus
    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus
    func delete(_ query: [String: Any]) -> OSStatus
}

public struct SystemKeychainOperations: KeychainItemOperations {
    public init() {}

    public func copyMatching(_ query: [String: Any]) -> (status: OSStatus, result: AnyObject?) {
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        return (status, result)
    }

    public func add(_ attributes: [String: Any]) -> OSStatus {
        SecItemAdd(attributes as CFDictionary, nil)
    }

    public func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus {
        SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
    }

    public func delete(_ query: [String: Any]) -> OSStatus {
        SecItemDelete(query as CFDictionary)
    }
}

public protocol CredentialStore: Sendable {
    func load() throws -> StoredCredentials?
    func save(_ credentials: StoredCredentials) throws
    func clear() throws
}

/// Stores access and refresh tokens in a dedicated, non-synchronizable
/// macOS Keychain generic password item (`kSecAttrSynchronizable = false`).
public final class KeychainCredentialStore: CredentialStore {
    public static let defaultService = "com.suebwj.xiaoyuzhou.exporter"
    public static let defaultAccount = "personal-readonly"
    public static let itemLabel = "Xiaoyuzhou Local Readonly Exporter"

    public let service: String
    public let account: String
    private let operations: KeychainItemOperations

    public init(
        service: String = KeychainCredentialStore.defaultService,
        account: String = KeychainCredentialStore.defaultAccount,
        operations: KeychainItemOperations = SystemKeychainOperations()
    ) {
        self.service = service
        self.account = account
        self.operations = operations
    }

    public func baseQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            // Explicitly pin to local device only; never sync via iCloud Keychain.
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
        ]
    }

    public func load() throws -> StoredCredentials? {
        var query = baseQuery()
        query[kSecReturnData as String] = kCFBooleanTrue as Any
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        let (status, result) = operations.copyMatching(query)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw ExporterError.credentialUnreadable(
                reason: "keychain_status",
                status: Int(status)
            )
        }
        guard let data = result as? Data else {
            throw ExporterError.credentialUnreadable(
                reason: "non_data_payload",
                status: nil
            )
        }
        let decoded: StoredCredentials
        do {
            decoded = try JSONDecoder().decode(StoredCredentials.self, from: data)
        } catch {
            throw ExporterError.credentialUnreadable(
                reason: "corrupt_json",
                status: nil
            )
        }
        guard !decoded.accessToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !decoded.refreshToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !decoded.deviceId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            throw ExporterError.credentialUnreadable(
                reason: "missing_required_fields",
                status: nil
            )
        }
        return decoded
    }

    public func save(_ credentials: StoredCredentials) throws {
        guard !credentials.accessToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !credentials.refreshToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !credentials.deviceId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            throw ExporterError.credentialSaveFailed(status: Int(errSecParam))
        }

        let payload: Data
        do {
            payload = try JSONEncoder().encode(credentials)
        } catch {
            throw ExporterError.credentialSaveFailed(status: Int(errSecInternalError))
        }

        let query = baseQuery()
        let updateAttributes: [String: Any] = [
            kSecValueData as String: payload,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            kSecAttrLabel as String: Self.itemLabel,
        ]

        // Attempt atomic in-place update first so existing tokens are replaced as one item.
        var status = operations.update(query, attributes: updateAttributes)
        if status == errSecItemNotFound {
            var addAttributes = query
            addAttributes[kSecValueData as String] = payload
            addAttributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            addAttributes[kSecAttrLabel as String] = Self.itemLabel
            status = operations.add(addAttributes)
            if status == errSecDuplicateItem {
                status = operations.update(query, attributes: updateAttributes)
            }
        }

        guard status == errSecSuccess else {
            throw ExporterError.credentialSaveFailed(status: Int(status))
        }
    }

    public func clear() throws {
        let status = operations.delete(baseQuery())
        if status != errSecSuccess && status != errSecItemNotFound {
            throw ExporterError.credentialSaveFailed(status: Int(status))
        }
    }
}
