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
