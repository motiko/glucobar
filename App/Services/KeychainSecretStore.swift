import Foundation
import GlucoBarCore
import Security

/// SecretStore backed by the Keychain (generic passwords, one service).
///
/// Builds signed with the GlucoBar provisioning profile (Developer ID releases, and local builds
/// set up as in Config/Signing.xcconfig) keep secrets in iCloud Keychain, so they reach every Mac
/// signed in to the same Apple Account, and also keep a copy in this device's own keychain: if
/// iCloud Keychain is turned off (which can remove the synced items from this device), GlucoBar
/// stays signed in. Builds without the profile (ad-hoc) can't use iCloud Keychain and use only
/// the local keychain.
struct KeychainSecretStore: SecretStore {
    var service = "dev.moti.glucobar"

    struct KeychainError: Error, LocalizedError {
        let status: OSStatus
        var errorDescription: String? { SecCopyErrorMessageString(status, nil) as String? ?? "OSStatus \(status)" }
    }

    /// Whether this build may use the data protection keychain, which iCloud Keychain needs. It
    /// requires an application-identifier entitlement, which only a provisioning profile grants.
    static let syncAvailable: Bool = {
        var q = KeychainSecretStore().syncedQuery("dev.moti.glucobar.probe")
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        return SecItemCopyMatching(q as CFDictionary, nil) != errSecMissingEntitlement
    }()

    private func syncedQuery(_ name: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: name,
         kSecUseDataProtectionKeychain as String: true,
         kSecAttrSynchronizable as String: true]
    }

    /// This device's own keychain (on macOS the file-based login keychain): not synced.
    private func loginQuery(_ name: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: name]
    }

    /// The synced secret if there is one, else this device's copy. A synced secret (e.g. set on
    /// another device) is copied locally, so it survives iCloud Keychain going away.
    func secret(named name: String) throws -> String? {
        let local = try read(loginQuery(name))
        guard Self.syncAvailable else { return local }
        let synced: String?
        do {
            synced = try read(syncedQuery(name))
        } catch {
            if let local { return local } // iCloud Keychain unreadable: fall back
            throw error
        }
        guard let synced else { return local }
        if synced != local { try? add(synced, loginQuery(name)) }
        return synced
    }

    func setSecret(_ value: String?, named name: String) throws {
        if Self.syncAvailable {
            try delete(syncedQuery(name))
        }
        try delete(loginQuery(name))
        guard let value else { return }
        if Self.syncAvailable {
            try add(value, syncedQuery(name))
        }
        try add(value, loginQuery(name))
    }

    private func read(_ query: [String: Any]) throws -> String? {
        var q = query
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        let status = SecItemCopyMatching(q as CFDictionary, &out)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = out as? Data else { throw KeychainError(status: status) }
        return String(data: data, encoding: .utf8)
    }

    private func add(_ value: String, _ query: [String: Any]) throws {
        var q = query
        q[kSecValueData as String] = Data(value.utf8)
        if q[kSecAttrSynchronizable as String] != nil {
            // Synced items can't be device-only; readable while locked so polling keeps working.
            q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        } else {
            #if os(iOS) || os(watchOS)
            q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            #endif
        }
        var status = SecItemAdd(q as CFDictionary, nil)
        if status == errSecDuplicateItem {
            // Another Mac synced the same secret in meanwhile; overwrite it.
            status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: Data(value.utf8)] as CFDictionary)
        }
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }

    private func delete(_ query: [String: Any]) throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError(status: status) }
    }
}
