import Foundation
import GlucoBarCore
import Observation
import WatchConnectivity
import WidgetKit
import os

/// The Watch app's state. It can't reach the Relay itself (no Tailscale on watchOS): the Relay
/// pushes its state here, and Snooze and refresh go through the iPhone app.
@MainActor @Observable
final class WatchModel {
    static let shared = WatchModel()

    private(set) var state: RelayState? = StateStore.load()
    private(set) var error: String?
    private(set) var isBusy = false

    private let log = Logger(subsystem: "dev.moti.glucobar.watchkitapp", category: "watch")
    private let session = WatchSession()

    func activate() {
        session.activate()
    }

    /// Keeps `new` if it's newer than what's shown, and refreshes the complications.
    @discardableResult
    func apply(_ new: RelayState) -> Bool {
        guard StateStore.save(new) else { return false }
        state = new
        WidgetCenter.shared.reloadAllTimelines()
        return true
    }

    // MARK: Through the iPhone

    /// Asks the iPhone for fresh state when it's reachable; otherwise the last push stays.
    func requestRefresh() {
        guard session.isReachable else { return }
        Task { await send([:]) }
    }

    func snooze(minutes: Int) async {
        guard session.isReachable else {
            error = "Snooze needs the iPhone nearby."
            return
        }
        await send([WatchMessage.snooze: minutes])
    }

    private func send(_ message: [String: Any]) async {
        isBusy = true
        defer { isBusy = false }
        do {
            let reply = try await session.send(UncheckedReply(value: message))
            if let state = WatchMessage.state(from: reply) {
                apply(state)
                error = nil
            } else {
                error = reply[WatchMessage.error] as? String ?? "No answer from the iPhone."
            }
        } catch {
            self.error = "iPhone: \(error.localizedDescription)"
        }
    }

    // MARK: Push registration

    func didReceive(deviceToken data: Data) {
        let token = data.map { String(format: "%02x", $0) }.joined()
        #if DEBUG
        let environment = DeviceRegistration.Environment.sandbox
        #else
        let environment = DeviceRegistration.Environment.production
        #endif
        pendingRegistration = DeviceRegistration(token: token, environment: environment, name: "Apple Watch", kind: .watch)
        sendRegistrationIfNeeded()
    }

    private var pendingRegistration: DeviceRegistration?
    private static let sentTokenKey = "sentToken"

    /// Hands the push token to the iPhone once per token; waits for the session to activate,
    /// since transfers before that are dropped.
    fileprivate func sendRegistrationIfNeeded() {
        let defaults = UserDefaults.standard
        guard session.isActivated, let registration = pendingRegistration,
              defaults.string(forKey: Self.sentTokenKey) != registration.token,
              let data = try? RelayAPI.encoder.encode(registration) else { return }
        session.transfer([WatchMessage.registration: data])
        defaults.set(registration.token, forKey: Self.sentTokenKey)
        log.notice("Handed the push token to the iPhone")
    }

    fileprivate func received(context: [String: Any]) {
        if let state = WatchMessage.state(from: context) { apply(state) }
    }
}

/// WatchConnectivity on the Watch side. Delegate callbacks arrive on a background queue.
private final class WatchSession: NSObject, WCSessionDelegate, @unchecked Sendable {
    var isActivated: Bool { WCSession.isSupported() && WCSession.default.activationState == .activated }
    var isReachable: Bool { isActivated && WCSession.default.isReachable }

    func activate() {
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    /// Queued delivery: arrives even if the iPhone app isn't running.
    func transfer(_ info: [String: Any]) {
        WCSession.default.transferUserInfo(info)
    }

    func send(_ message: UncheckedReply) async throws -> [String: Any] {
        let reply = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UncheckedReply, Error>) in
            WCSession.default.sendMessage(message.value, replyHandler: { continuation.resume(returning: UncheckedReply(value: $0)) },
                                          errorHandler: { continuation.resume(throwing: $0) })
        }
        return reply.value
    }

    func session(_ session: WCSession, activationDidCompleteWith state: WCSessionActivationState, error: Error?) {
        let context = UncheckedReply(value: session.receivedApplicationContext)
        Task { @MainActor in
            WatchModel.shared.received(context: context.value)
            WatchModel.shared.sendRegistrationIfNeeded()
        }
    }

    func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        let context = UncheckedReply(value: applicationContext)
        Task { @MainActor in WatchModel.shared.received(context: context.value) }
    }
}

/// A WatchConnectivity dictionary carried across actors (plist values only).
private struct UncheckedReply: @unchecked Sendable {
    let value: [String: Any]
}
