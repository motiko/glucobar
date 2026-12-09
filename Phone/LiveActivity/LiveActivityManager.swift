@preconcurrency import ActivityKit
import Foundation
import GlucoBarCore
import os

/// Runs the GlucoBar Live Activity on the iPhone. The Relay keeps it current by push and starts
/// a fresh one (push-to-start) before iOS' 8-hour limit; this hands the Relay the tokens it needs,
/// starts one right away when the app opens, and updates it from the app's own refreshes too.
@MainActor
final class LiveActivityManager {
    static let shared = LiveActivityManager()
    private static let enabledKey = "liveActivityEnabled"
    private let log = Logger(subsystem: "dev.moti.glucobar", category: "liveActivity")
    private var observing = false
    private var observed: Set<String> = []
    private var startToken: String?

    var isEnabled: Bool {
        get { UserDefaults.standard.object(forKey: Self.enabledKey) as? Bool ?? true }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.enabledKey)
            Task { newValue ? await enable() : await disable() }
        }
    }

    /// Called at launch, including background launches iOS makes to deliver a token.
    func observe() {
        guard !observing else { return }
        observing = true
        Task {
            for await data in Activity<GlucoseActivityAttributes>.pushToStartTokenUpdates {
                let token = Self.hex(data)
                startToken = token
                if isEnabled { await PhoneModel.shared.register(token: token, kind: .liveActivityStart) }
            }
        }
        Task {
            for await activity in Activity<GlucoseActivityAttributes>.activityUpdates { watch(activity) }
        }
        for activity in Activity<GlucoseActivityAttributes>.activities { watch(activity) }
    }

    private func watch(_ activity: Activity<GlucoseActivityAttributes>) {
        guard observed.insert(activity.id).inserted else { return }
        Task {
            for await data in activity.pushTokenUpdates {
                guard isEnabled else { await activity.end(nil, dismissalPolicy: .immediate); return }
                await endOthers(than: activity)
                await PhoneModel.shared.register(token: Self.hex(data), kind: .liveActivity)
            }
        }
    }

    /// A new activity (started here or by the Relay) replaces the older ones.
    private func endOthers(than keep: Activity<GlucoseActivityAttributes>) async {
        for other in Activity<GlucoseActivityAttributes>.activities where other.id != keep.id {
            await other.end(nil, dismissalPolicy: .immediate)
        }
    }

    /// Updates the running activity from the app's own state, or starts one while the app is open.
    func show(_ state: RelayState, appActive: Bool) async {
        guard isEnabled, let glance = LiveGlance(state) else { return }
        let content = ActivityContent(state: glance, staleDate: glance.staleDate)
        let running = Activity<GlucoseActivityAttributes>.activities.filter { $0.activityState == .active }
        if let activity = running.last {
            if activity.content.state.readingTime <= glance.readingTime { await activity.update(content) }
        } else if appActive, ActivityAuthorizationInfo().areActivitiesEnabled {
            do {
                _ = try Activity.request(attributes: GlucoseActivityAttributes(), content: content, pushType: .token)
            } catch {
                log.error("Live Activity not started: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func enable() async {
        if let startToken { await PhoneModel.shared.register(token: startToken, kind: .liveActivityStart) }
        if let state = PhoneModel.shared.state { await show(state, appActive: true) }
    }

    /// Ends the activity and tells the Relay to stop starting new ones.
    private func disable() async {
        for activity in Activity<GlucoseActivityAttributes>.activities { await activity.end(nil, dismissalPolicy: .immediate) }
        await PhoneModel.shared.removeTokens(kinds: [.liveActivityStart, .liveActivity])
    }

    private static func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }
}
