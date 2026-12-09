import Foundation
import GlucoBarCore

/// The latest RelayState on the Watch, shared by the Watch app and its complications through
/// the App Group. Written whenever a push or the iPhone brings a newer one.
enum StateStore {
    static let appGroup = "group.dev.moti.glucobar"
    private static let key = "relayState"

    private static var defaults: UserDefaults { UserDefaults(suiteName: appGroup) ?? .standard }

    static func load() -> RelayState? {
        defaults.data(forKey: key).flatMap { try? RelayAPI.decoder.decode(RelayState.self, from: $0) }
    }

    /// Saves `state` unless the stored one is newer (pushes and iPhone replies can cross).
    /// Returns whether it was saved.
    @discardableResult
    static func save(_ state: RelayState) -> Bool {
        if let stored = load(), let storedPoll = stored.lastPoll, let poll = state.lastPoll, storedPoll > poll {
            return false
        }
        guard let data = try? RelayAPI.encoder.encode(state) else { return false }
        defaults.set(data, forKey: key)
        return true
    }
}
