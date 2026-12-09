import Foundation
import GlucoBarCore
import Observation
import UIKit
import os

/// The iPhone app's state: the Relay's view of the Patient's glucose, and the shared config.
@MainActor @Observable
final class PhoneModel {
    static let shared = PhoneModel()

    private(set) var state: RelayState?
    private(set) var relayError: String?
    private(set) var lastFetch: Date?
    private(set) var config: GlucoBarConfig?
    private(set) var configError: String?
    private(set) var isRefreshing = false

    private let secrets = KeychainSecretStore()
    private let log = Logger(subsystem: "dev.moti.glucobar", category: "phone")
    private var pollTask: Task<Void, Never>?
    private var deviceToken: String?
    private var registeredToken: String?

    var unit: GlucoseUnit { state?.unit ?? config?.displayUnit(patientUnit: nil) ?? .mgPerDL }

    // MARK: Config in the iCloud container

    private var containerFile: URL? {
        FileManager.default.url(forUbiquityContainerIdentifier: SettingsSync.containerIdentifier)?
            .appendingPathComponent("Documents/config.json")
    }

    func loadConfig() async {
        let file = await Task.detached { [weak self] in await self?.containerFileOffMain() }.value
        guard let file else {
            configError = "iCloud Drive is off, or this iPhone isn't signed in to iCloud."
            return
        }
        if !FileManager.default.fileExists(atPath: file.path) {
            try? FileManager.default.startDownloadingUbiquitousItem(at: file)
            for _ in 0..<20 where !FileManager.default.fileExists(atPath: file.path) {
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
        var readError: NSError?
        var loaded: GlucoBarConfig?
        var decodeError: Error?
        NSFileCoordinator().coordinate(readingItemAt: file, options: [], error: &readError) { url in
            do { loaded = try JSONDecoder().decode(GlucoBarConfig.self, from: Data(contentsOf: url)) } catch { decodeError = error }
        }
        if let loaded {
            config = loaded
            configError = nil
        } else {
            configError = "Settings not found in iCloud Drive → GlucoBar. Turn on “Sync settings via iCloud” on a Mac. "
                + (decodeError ?? readError).map { "(\($0.localizedDescription))" }.orEmpty
        }
    }

    private nonisolated func containerFileOffMain() async -> URL? {
        FileManager.default.url(forUbiquityContainerIdentifier: SettingsSync.containerIdentifier)?
            .appendingPathComponent("Documents/config.json")
    }

    /// Writes the edited config back; Macs and the Relay pick it up through iCloud.
    func save(_ new: GlucoBarConfig) {
        guard let file = containerFile else { configError = "iCloud Drive is unavailable."; return }
        var coordError: NSError?
        var writeError: Error?
        NSFileCoordinator().coordinate(writingItemAt: file, options: .forReplacing, error: &coordError) { url in
            do { try ConfigStore(url: url).save(new) } catch { writeError = error }
        }
        if let error = writeError ?? coordError {
            configError = "Could not save: \(error.localizedDescription)"
        } else {
            config = new
            configError = nil
        }
    }

    // MARK: Relay

    private func client() throws -> RelayClient {
        // The Relay publishes its address in iCloud Keychain too, which often syncs before iCloud Drive.
        let address = config?.relay?.url ?? (try? secrets.secret(named: RelayConfig.urlSecret)) ?? nil
        guard let address, let url = URL(string: address) else {
            throw RelaySetupError("No Relay in the settings yet." + (configError.map { " \($0)" } ?? ""))
        }
        let tokenSecret = config?.relay?.tokenSecret ?? RelayConfig(url: "").tokenSecret
        guard let token = try secrets.secret(named: tokenSecret), !token.isEmpty else {
            throw RelaySetupError("No Relay token in iCloud Keychain yet (turn on iCloud Keychain on this iPhone).")
        }
        return RelayClient(baseURL: url, token: token)
    }

    struct RelaySetupError: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    func refresh() async {
        isRefreshing = true
        defer { isRefreshing = false }
        await loadConfig() // cheap; picks up edits synced from other devices
        do {
            let fresh = try await client().state()
            state = fresh
            relayError = nil
            lastFetch = Date()
            WatchBridge.shared.send(fresh)
            await registerIfNeeded()
            await registerWatchIfNeeded()
        } catch {
            relayError = Self.describe(error)
        }
    }

    func snooze(minutes: Int) async {
        do {
            let fresh = try await client().snooze(minutes: minutes)
            state = fresh
            relayError = nil
            WatchBridge.shared.send(fresh)
        } catch {
            relayError = "Snooze failed: " + Self.describe(error)
        }
    }

    /// Polls while the app is in the foreground.
    func startPolling() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                try? await Task.sleep(for: .seconds(60))
            }
        }
    }

    func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
    }

    // MARK: Push registration

    func didReceive(deviceToken data: Data) {
        deviceToken = data.map { String(format: "%02x", $0) }.joined()
        Task { await registerIfNeeded() }
    }

    private func registerIfNeeded() async {
        guard let deviceToken, deviceToken != registeredToken else { return }
        #if DEBUG
        let environment = DeviceRegistration.Environment.sandbox
        #else
        let environment = DeviceRegistration.Environment.production
        #endif
        do {
            try await client().register(DeviceRegistration(token: deviceToken, environment: environment,
                                                            name: UIDevice.current.name))
            registeredToken = deviceToken
            log.notice("Registered for Push Actions")
        } catch {
            log.error("Push registration failed: \(Self.describe(error), privacy: .public)")
        }
    }

    // MARK: Watch

    private static let watchRegistrationKey = "watchRegistration"
    /// In memory only, like `registeredToken`: re-registering once per launch repairs a Relay
    /// that lost or mis-stored the Watch.
    private var registeredWatchToken: String?

    /// The Watch's push token, handed over by WatchBridge; kept until the Relay has it.
    func registerWatch(_ registration: DeviceRegistration) async {
        if let data = try? RelayAPI.encoder.encode(registration) {
            UserDefaults.standard.set(data, forKey: Self.watchRegistrationKey)
        }
        await registerWatchIfNeeded()
    }

    private func registerWatchIfNeeded() async {
        let defaults = UserDefaults.standard
        guard let data = defaults.data(forKey: Self.watchRegistrationKey),
              let registration = try? RelayAPI.decoder.decode(DeviceRegistration.self, from: data),
              registration.token != registeredWatchToken else { return }
        do {
            try await client().register(registration)
            registeredWatchToken = registration.token
            log.notice("Registered the Watch for state pushes")
        } catch {
            log.error("Watch registration failed: \(Self.describe(error), privacy: .public)")
        }
    }

    private static func describe(_ error: Error) -> String {
        if let e = error as? URLError {
            switch e.code {
            case .timedOut, .cannotConnectToHost, .networkConnectionLost, .notConnectedToInternet, .cannotFindHost:
                return "Can't reach the Relay. Is Tailscale on?"
            default: break
            }
        }
        return (error as? LocalizedError)?.errorDescription ?? String(describing: error)
    }
}

private extension Optional where Wrapped == String {
    var orEmpty: String { self ?? "" }
}
