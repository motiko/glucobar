import Foundation
import GlucoBarCore
import WatchConnectivity
import os

/// The iPhone's side of the Watch app: the Watch can't reach the Relay on the tailnet, so the
/// iPhone registers the Watch's push token with the Relay, carries Snooze and refresh requests to
/// it, and hands the Watch fresh state while the iPhone app runs. iOS wakes the app in the
/// background for messages from the Watch.
final class WatchBridge: NSObject, WCSessionDelegate, @unchecked Sendable {
    static let shared = WatchBridge()
    private let log = Logger(subsystem: "dev.moti.glucobar", category: "watch")

    func activate() {
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    /// Hands the latest state, and the Relay's public address when it has one, to the Watch;
    /// it keeps only the most recent context.
    func send(_ state: RelayState, relay: WatchMessage.RelayAccess?) {
        let session = WCSession.default
        guard WCSession.isSupported(), session.activationState == .activated, session.isPaired,
              session.isWatchAppInstalled,
              let data = try? RelayAPI.encoder.encode(state.compacted()) else { return }
        var context: [String: Any] = [WatchMessage.state: data]
        if let relay, let access = try? JSONEncoder().encode(relay) { context[WatchMessage.relay] = access }
        do { try session.updateApplicationContext(context) } catch {
            log.error("Watch context update failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: WCSessionDelegate

    func session(_ session: WCSession, activationDidCompleteWith state: WCSessionActivationState, error: Error?) {
        if let error { log.error("Watch session: \(error.localizedDescription, privacy: .public)") }
    }

    func sessionDidBecomeInactive(_ session: WCSession) {}

    func sessionDidDeactivate(_ session: WCSession) {
        session.activate() // the user switched to another Watch
    }

    /// The Watch's push token (queued delivery, so it arrives even if the iPhone app was closed).
    func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        guard let registration = WatchMessage.registration(from: userInfo) else { return }
        Task { @MainActor in await PhoneModel.shared.registerWatch(registration) }
    }

    func session(_ session: WCSession, didReceiveMessage message: [String: Any],
                 replyHandler: @escaping ([String: Any]) -> Void) {
        let reply = UncheckedSendable(replyHandler)
        let snoozeMinutes = message[WatchMessage.snooze] as? Int
        Task { @MainActor in
            let model = PhoneModel.shared
            if let snoozeMinutes {
                await model.snooze(minutes: snoozeMinutes)
            } else {
                await model.refresh()
            }
            if let state = model.state, model.relayError == nil,
               let data = try? RelayAPI.encoder.encode(state.compacted()) {
                reply.value([WatchMessage.state: data])
            } else {
                reply.value([WatchMessage.error: model.relayError ?? "The iPhone has no Reading yet."])
            }
        }
    }
}
