import GlucoBarCore
import SwiftUI
import WatchKit
import os

@main
struct GlucoBarWatchApp: App {
    @WKApplicationDelegateAdaptor(WatchAppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase
    private let model = WatchModel.shared

    var body: some Scene {
        WindowGroup {
            WatchGlanceView(model: model)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { model.requestRefresh() }
        }
    }
}

/// Push registration and the Relay's state pushes.
final class WatchAppDelegate: NSObject, WKApplicationDelegate {
    func applicationDidFinishLaunching() {
        if CommandLine.arguments.contains("-demo") { return showDemo() }
        WatchModel.shared.activate()
        WKApplication.shared().registerForRemoteNotifications()
        Self.scheduleRefresh()
    }

    /// Background refreshes fetch from the Relay directly when it has a public URL; watchOS
    /// runs them about every 15 minutes at best (more often with a complication on the face).
    static func scheduleRefresh() {
        WKApplication.shared().scheduleBackgroundRefresh(withPreferredDate: Date().addingTimeInterval(15 * 60),
                                                         userInfo: nil) { _ in }
    }

    func handle(_ backgroundTasks: Set<WKRefreshBackgroundTask>) {
        for task in backgroundTasks {
            guard let refresh = task as? WKApplicationRefreshBackgroundTask else {
                task.setTaskCompletedWithSnapshot(false)
                continue
            }
            let done = UncheckedTask(task: refresh)
            Task { @MainActor in
                await WatchModel.shared.refresh()
                Self.scheduleRefresh()
                done.task.setTaskCompletedWithSnapshot(false)
            }
        }
    }

    /// `-demo`: fake Readings shaped like a Relay push, without an iPhone or Relay.
    private func showDemo() {
        Task { @MainActor in
            guard let snap = try? await DemoGlucoseSource().fetch() else { return }
            var state = RelayState(lastPoll: Date())
            state.merge(snap.readings, now: Date())
            state.delta = Delta.compute(Array(state.readings.suffix(12)))
            if let g = state.latest?.glucose, state.range(of: g) != .inRange {
                state.firing = [g < state.thresholds.low ? .low : .high]
            }
            WatchModel.shared.apply(state.compacted())
        }
    }

    func didRegisterForRemoteNotifications(withDeviceToken deviceToken: Data) {
        MainActor.assumeIsolated { WatchModel.shared.didReceive(deviceToken: deviceToken) }
    }

    func didFailToRegisterForRemoteNotificationsWithError(_ error: Error) {
        print("Push registration failed: \(error)")
    }

    func didReceiveRemoteNotification(_ userInfo: [AnyHashable: Any]) async -> WKBackgroundFetchResult {
        guard let state = WatchPush.state(from: userInfo) else {
            Logger(subsystem: "dev.moti.glucobar.watchkitapp", category: "watch").error("Push without a readable state")
            return .noData
        }
        return await MainActor.run { WatchModel.shared.apply(state) } ? .newData : .noData
    }
}

/// Carries a background task to the main actor; WatchKit accepts completion from any thread.
private struct UncheckedTask: @unchecked Sendable {
    let task: WKApplicationRefreshBackgroundTask
}
