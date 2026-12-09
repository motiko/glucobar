import Foundation
import GlucoBarCore
import Observation
import WatchConnectivity
import WidgetKit
import os

/// The Watch app's state. The Relay pushes its state here. With a public Relay URL (handed over
/// by the iPhone) the Watch also asks the Relay itself; otherwise Snooze and refresh go
/// through the iPhone app (no Tailscale on watchOS).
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
        error = nil // a fresh state supersedes an earlier Snooze failure
        WidgetCenter.shared.reloadAllTimelines()
        return true
    }

    // MARK: Through the iPhone

    /// Fetches fresh state from the Relay directly, or through the iPhone when that fails.
    /// Best effort: the Relay's pushes are the main path, so a failure is only logged.
    func requestRefresh() {
        Task { await refresh() }
    }

    func refresh() async {
        // The complications may have fetched something newer meanwhile.
        if let stored = StateStore.load(), (stored.lastPoll ?? .distantPast) > (state?.lastPoll ?? .distantPast) {
            state = stored
        }
        if let client = relayClient() {
            do {
                apply(try await client.state())
                return
            } catch {
                log.notice("Relay refresh failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        guard session.isReachable else { return }
        do {
            let reply = try await session.send(UncheckedReply(value: [:]))
            if let state = WatchMessage.state(from: reply) { apply(state) }
        } catch {
            log.notice("Refresh through the iPhone failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    func snooze(minutes: Int) async {
        isBusy = true
        defer { isBusy = false }
        if let client = relayClient() {
            do {
                apply(try await client.snooze(minutes: minutes))
                return
            } catch {
                log.notice("Relay Snooze failed, trying the iPhone: \(error.localizedDescription, privacy: .public)")
            }
        }
        guard session.isReachable else {
            error = Self.notReachable
            return
        }
        do {
            let reply = try await session.send(UncheckedReply(value: [WatchMessage.snooze: minutes]))
            if let state = WatchMessage.state(from: reply) {
                apply(state)
            } else {
                error = "Snooze failed: " + (reply[WatchMessage.error] as? String ?? "no answer from the iPhone.")
            }
        } catch let e as WCError where e.code == .notReachable {
            error = Self.notReachable
        } catch {
            self.error = "Snooze failed: \(error.localizedDescription)"
        }
    }

    // MARK: The Relay, directly

    private func relayClient() -> RelayClient? {
        guard let access = WatchKeychain.relayAccess, let url = URL(string: access.url) else { return nil }
        return RelayClient(baseURL: url, token: access.token)
    }

    private static let notReachable = "Can't reach the Relay or the iPhone. Try again, or Snooze on the iPhone."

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
        let access = WatchMessage.relayAccess(from: context)
        if access != WatchKeychain.relayAccess { WatchKeychain.relayAccess = access }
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
