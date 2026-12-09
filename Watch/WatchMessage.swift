import Foundation
import GlucoBarCore

/// Keys of the WatchConnectivity messages between the iPhone and Watch apps. Compiled into both.
enum WatchMessage {
    /// iPhone → Watch (application context, message reply): compacted RelayState JSON.
    static let state = "state"
    /// iPhone → Watch (message reply): why there's no state.
    static let error = "error"
    /// Watch → iPhone (message): Snooze for this many minutes. A message without it asks for a refresh.
    static let snooze = "snooze"
    /// Watch → iPhone (user info): the Watch's push registration, JSON.
    static let registration = "registration"

    /// iPhone → Watch (application context): RelayAccess JSON, while the Relay has a public URL.
    static let relay = "relay"

    /// How the Watch reaches the Relay without the tailnet.
    struct RelayAccess: Codable, Equatable, Sendable {
        var url: String
        var token: String
    }

    static func relayAccess(from info: [String: Any]) -> RelayAccess? {
        (info[relay] as? Data).flatMap { try? JSONDecoder().decode(RelayAccess.self, from: $0) }
    }

    static func registration(from info: [String: Any]) -> DeviceRegistration? {
        (info[registration] as? Data).flatMap { try? RelayAPI.decoder.decode(DeviceRegistration.self, from: $0) }
    }

    static func state(from info: [String: Any]) -> RelayState? {
        (info[state] as? Data).flatMap { try? RelayAPI.decoder.decode(RelayState.self, from: $0) }
    }
}
