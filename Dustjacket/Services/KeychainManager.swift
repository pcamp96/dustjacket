import Foundation
import Security

/// Generic-password items for the app's service. `AuthSession` stores the credential through
/// `KeychainCredentialStore`; the bare-token item (`hardcover_bearer_token`) is only read to migrate
/// installs from before OAuth.
enum KeychainManager {
    private static let service = "com.campanale.dustjacket"
    private static let tokenKey = "hardcover_bearer_token"

    // MARK: - Items by account

    /// Replaces the item in place, so a save that fails leaves the old one as it was.
    static func save(data: Data, account: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let values: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        var status = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(values) { $1 } as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            throw KeychainError.saveFailed(status)
        }
    }

    /// Nil only when there is no such item. Throws when it can't be read, as while the iPhone is locked.
    static func loadData(account: String) throws -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        return try value(status: status, result: result)
    }

    static func value(status: OSStatus, result: AnyObject?) throws -> Data? {
        switch status {
        case errSecSuccess: return result as? Data
        case errSecItemNotFound: return nil
        default: throw KeychainError.unreadable(status)
        }
    }

    static func delete(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }

    // MARK: - Legacy bare token

    static func save(token: String) throws {
        guard let data = token.data(using: .utf8) else {
            throw KeychainError.encodingFailed
        }
        try save(data: data, account: tokenKey)
    }

    static func loadToken() throws -> String? {
        try loadData(account: tokenKey).flatMap { String(data: $0, encoding: .utf8) }
    }

    static func deleteToken() {
        delete(account: tokenKey)
    }
}

enum KeychainError: LocalizedError {
    case encodingFailed
    case saveFailed(OSStatus)
    /// The item may exist, but can't be read now.
    case unreadable(OSStatus)

    var errorDescription: String? {
        switch self {
        case .encodingFailed:
            return "Failed to encode token data"
        case .saveFailed(let status):
            return "Keychain save failed with status: \(status)"
        case .unreadable(let status):
            return "Keychain read failed with status: \(status)"
        }
    }
}
