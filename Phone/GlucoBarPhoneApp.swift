import GlucoBarCore
import SwiftUI
import UserNotifications

@main
struct GlucoBarPhoneApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase
    private let model = PhoneModel.shared

    var body: some Scene {
        WindowGroup {
            GlanceView(model: model)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { model.startPolling() } else { model.stopPolling() }
        }
    }
}

/// Push registration and the Snooze buttons on Alert notifications.
final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    static let alertCategory = "GLUCOBAR_ALERT"
    static let snoozeMinutes = [15, 30, 60]

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        WatchBridge.shared.activate()
        MainActor.assumeIsolated { LiveActivityManager.shared.observe() }
        if CommandLine.arguments.contains("-demo") {
            // Fake Readings shaped like the Relay's, to see the Live Activity without a Relay.
            Task { @MainActor in
                guard let snap = try? await DemoGlucoseSource().fetch() else { return }
                var state = RelayState(lastPoll: Date())
                state.merge(snap.readings, now: Date())
                state.delta = Delta.compute(Array(state.readings.suffix(12)))
                await LiveActivityManager.shared.show(state, appActive: true)
            }
            return true
        }
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        let actions = Self.snoozeMinutes.map {
            UNNotificationAction(identifier: "SNOOZE_\($0)", title: "Snooze \($0) min", options: [])
        }
        center.setNotificationCategories([
            UNNotificationCategory(identifier: Self.alertCategory, actions: actions, intentIdentifiers: []),
        ])
        center.requestAuthorization(options: [.alert, .sound, .badge, .timeSensitive]) { granted, _ in
            guard granted else { return }
            DispatchQueue.main.async { application.registerForRemoteNotifications() }
        }
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        MainActor.assumeIsolated { PhoneModel.shared.didReceive(deviceToken: deviceToken) }
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        print("Push registration failed: \(error)")
    }

    /// Show Alerts as banners even while the app is open.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        Task { @MainActor in await PhoneModel.shared.refresh() }
        completionHandler([.banner, .sound, .list])
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let id = response.actionIdentifier
        guard id.hasPrefix("SNOOZE_"), let minutes = Int(id.dropFirst("SNOOZE_".count)) else {
            completionHandler()
            return
        }
        let done = UncheckedSendable(completionHandler)
        Task { @MainActor in
            await PhoneModel.shared.snooze(minutes: minutes)
            done.value()
        }
    }
}

/// Carries a non-Sendable completion handler across to the main actor; UIKit calls it on any thread.
struct UncheckedSendable<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}
