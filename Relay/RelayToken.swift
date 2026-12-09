import Foundation
import GlucoBarCore
import Security

enum RelayToken {
    /// The bearer token every Device sends; created on first use and synced through iCloud Keychain.
    static func ensure(in secrets: SecretStore, named name: String) throws -> String {
        if let existing = try secrets.secret(named: name), !existing.isEmpty { return existing }
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw CocoaError(.featureUnsupported)
        }
        let token = bytes.map { String(format: "%02x", $0) }.joined()
        try secrets.setSecret(token, named: name)
        return token
    }
}
