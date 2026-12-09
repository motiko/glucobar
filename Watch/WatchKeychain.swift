import Foundation
import Security

/// The Relay's public address and token on this Watch, handed over by the iPhone. Kept in the
/// Watch's keychain (not synced) under the App Group, so the complications can fetch too;
/// readable after the first unlock so background refreshes work.
enum WatchKeychain {
    private static func query(shared: Bool) -> [String: Any] {
        var q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "dev.moti.glucobar.watchkitapp",
            kSecAttrAccount as String: "relayAccess",
        ]
        if shared { q[kSecAttrAccessGroup as String] = StateStore.appGroup }
        return q
    }

    static var relayAccess: WatchMessage.RelayAccess? {
        get {
            if let access = read(query(shared: true)) { return access }
            // Builds before the complications fetched kept it in the app's own group.
            guard let legacy = read(query(shared: false)) else { return nil }
            relayAccess = legacy
            return legacy
        }
        set {
            SecItemDelete(query(shared: true) as CFDictionary)
            SecItemDelete(query(shared: false) as CFDictionary)
            guard let newValue, let data = try? JSONEncoder().encode(newValue) else { return }
            var item = query(shared: true)
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            SecItemAdd(item as CFDictionary, nil)
        }
    }

    private static func read(_ base: [String: Any]) -> WatchMessage.RelayAccess? {
        var q = base
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return try? JSONDecoder().decode(WatchMessage.RelayAccess.self, from: data)
    }
}
