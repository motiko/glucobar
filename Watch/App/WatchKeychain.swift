import Foundation
import Security

/// The Relay's public address and token on this Watch, handed over by the iPhone. Kept in the
/// Watch's own keychain (not synced), readable after the first unlock so background refreshes work.
enum WatchKeychain {
    private static var base: [String: Any] { [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "dev.moti.glucobar.watchkitapp",
        kSecAttrAccount as String: "relayAccess",
    ] }

    static var relayAccess: WatchMessage.RelayAccess? {
        get {
            var query = base
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            var item: CFTypeRef?
            guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
            return try? JSONDecoder().decode(WatchMessage.RelayAccess.self, from: data)
        }
        set {
            SecItemDelete(base as CFDictionary)
            guard let newValue, let data = try? JSONEncoder().encode(newValue) else { return }
            var item = base
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            SecItemAdd(item as CFDictionary, nil)
        }
    }
}
