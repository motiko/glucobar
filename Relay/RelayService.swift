import Foundation
import GlucoBarCore
import os

/// The Relay (docs/adr/0004): polls the Glucose Source around the clock, owns Alert and Snooze
/// state, sends Push Actions to the GlucoBar iPhone app and its state to the Watch app, and
/// serves its state to Devices.
///
/// For now it performs Push Actions only: Macs still send ntfy/Telegram/Webhook themselves
/// until they become Relay-aware, so the Relay doing them too would send every message twice.
actor RelayService {
    private let secrets: SecretStore
    private let log = Logger(subsystem: "dev.moti.glucobar.relay", category: "relay")
    private let apns = APNsClient()
    private var server: HTTPServer?

    private var config = GlucoBarConfig()
    private var configStamp: Date?
    /// Keeps the Relay's own config.json in step with CloudKit (docs/adr/0006).
    private let syncer = ConfigSyncer(fileURL: RelayService.configURL, cloud: CloudKitConfigCloud())
    private var lastSyncError: String?
    private var source: (any GlucoseSource)?
    private var sourceKey: String?
    private var tracker = AlertTracker()
    private var state = RelayState()
    private var devices: Set<DeviceRegistration> = []
    private var token: String?
    private var consecutiveFailures = 0
    /// The last state push to Watches: when, for which Reading, and what it showed at a glance.
    private var lastWatchPush: (at: Date, reading: Date?, glance: String)?
    /// Live Activity: when each update token arrived (≈ when its activity started), the last
    /// update sent, and the last push-to-start (so a start that doesn't take isn't repeated often).
    private var liveActivitySince: [String: Date] = [:]
    private var lastLiveUpdate: (at: Date, highAt: Date, reading: Date?, glance: String)?
    private var lastLiveStart: Date?

    /// After start, give the Source this long before Signal Loss may fire.
    private let startGrace: TimeInterval = 120

    init(secrets: SecretStore) {
        self.secrets = secrets
    }

    // MARK: Files

    private static var storeURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("GlucoBarRelay/relay.json")
    }

    /// The Relay's copy of the shared config, synced through CloudKit.
    private static var configURL: URL {
        storeURL.deletingLastPathComponent().appendingPathComponent("config.json")
    }

    /// What survives a restart: registered Devices and the Reading history.
    private struct Stored: Codable {
        var devices: [DeviceRegistration]
        var readings: [Reading]
        var liveActivitySince: [String: Date]?
    }

    private func loadStore() {
        guard let data = try? Data(contentsOf: Self.storeURL),
              let stored = try? RelayAPI.decoder.decode(Stored.self, from: data) else { return }
        devices = Set(stored.devices)
        liveActivitySince = stored.liveActivitySince ?? [:]
        state.merge(stored.readings, now: Date())
    }

    private func saveStore() {
        let stored = Stored(devices: devices.sorted { $0.token < $1.token }, readings: state.readings,
                            liveActivitySince: liveActivitySince)
        do {
            try FileManager.default.createDirectory(at: Self.storeURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try RelayAPI.encoder.encode(stored).write(to: Self.storeURL, options: .atomic)
        } catch {
            log.error("Could not save relay.json: \(String(describing: error), privacy: .public)")
        }
    }

    // MARK: Lifecycle

    func start() async {
        log.notice("Relay starting")
        seedConfigFromContainer()
        loadStore()
        await syncConfig()
        tracker.suppress(.signalLoss, until: Date().addingTimeInterval(startGrace))
        reloadConfigIfChanged()
        startServer()
        while !Task.isCancelled {
            let delay = await pollOnce()
            try? await Task.sleep(for: .seconds(delay))
        }
    }

    private func startServer() {
        let port = config.relay.flatMap { URL(string: $0.url)?.port }.map(UInt16.init) ?? UInt16(RelayAPI.defaultPort)
        do {
            let server = try HTTPServer(port: port) { [weak self] request in
                guard let self else { return .status(503) }
                return await self.handle(request)
            }
            server.start { [log] state in
                log.notice("HTTP listener on :\(port, privacy: .public): \(String(describing: state), privacy: .public)")
            }
            self.server = server
        } catch {
            log.fault("Cannot listen on :\(port, privacy: .public): \(String(describing: error), privacy: .public)")
        }
    }

    /// A Relay that read config.json from the iCloud container (before CloudKit) starts its own
    /// copy from that file, then uploads it if CloudKit has none yet.
    private func seedConfigFromContainer() {
        guard !FileManager.default.fileExists(atPath: Self.configURL.path) else { return }
        let container = FileManager.default.url(forUbiquityContainerIdentifier: LegacySettingsSync.containerIdentifier)
        let legacy = LegacySettingsSync(localURL: Self.configURL, cloudRoot: container ?? LegacySettingsSync.container)
        guard let data = legacy.containerCopy() else { return }
        do {
            try FileManager.default.createDirectory(at: Self.configURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: Self.configURL, options: .atomic)
            log.notice("Config seeded from the iCloud container")
        } catch {
            log.error("Could not seed config.json: \(String(describing: error), privacy: .public)")
        }
    }

    private func syncConfig() async {
        do {
            let outcome = try await syncer.sync()
            if outcome == .pushed || outcome == .pulled {
                log.notice("Config \(outcome == .pushed ? "uploaded to" : "updated from", privacy: .public) iCloud")
            }
            lastSyncError = nil
        } catch {
            let reason = CloudKitConfigCloud.describe(error)
            if reason != lastSyncError {
                log.error("Config sync failed (using the local copy): \(String(describing: error), privacy: .public)")
            }
            lastSyncError = reason
        }
    }

    /// Re-reads config.json when it changed (it is edited on any Device and synced through CloudKit).
    private func reloadConfigIfChanged() {
        let url = Self.configURL
        let stamp: Date?
        do {
            stamp = try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
        } catch {
            log.error("config.json not available at \(url.path, privacy: .public): \(String(describing: error), privacy: .public)")
            return
        }
        guard stamp != configStamp || configStamp == nil else { return }
        do {
            config = try JSONDecoder().decode(GlucoBarConfig.self, from: Data(contentsOf: url))
            configStamp = stamp ?? Date()
            log.notice("Config loaded")
        } catch {
            log.error("config.json not readable: \(String(describing: error), privacy: .public)")
            return
        }
        if let relay = config.relay {
            token = try? RelayToken.ensure(in: secrets, named: relay.tokenSecret)
            if ((try? secrets.secret(named: RelayConfig.urlSecret)) ?? nil) != relay.url {
                try? secrets.setSecret(relay.url, named: RelayConfig.urlSecret)
            }
            let pem = relay.apnsKeyId.flatMap { _ in (try? secrets.secret(named: relay.apnsKeySecret)) ?? nil }
            let credentials = relay.apnsKeyId.flatMap { keyId in
                pem.map { APNsClient.Credentials(keyId: keyId, teamId: relay.apnsTeamId, topic: relay.apnsTopic, pem: $0) }
            }
            if credentials == nil { log.error("No APNs key: Push Actions can't be sent") }
            Task { await apns.configure(credentials) }
        } else {
            token = try? RelayToken.ensure(in: secrets, named: RelayConfig(url: "").tokenSecret)
        }
        let llu = config.libreLinkUp
        let key = [llu.email ?? "", llu.patientId ?? "", llu.region ?? "", llu.versionHeader].joined(separator: "|")
        if key != sourceKey {
            sourceKey = key
            source = makeSource()
        }
    }

    private func makeSource() -> (any GlucoseSource)? {
        let llu = config.libreLinkUp
        guard let email = llu.email, let password = (try? secrets.secret(named: llu.passwordSecret)) ?? nil else {
            log.error("No LibreLinkUp credentials (email in config, password in iCloud Keychain)")
            return nil
        }
        return LibreLinkUpSource(settings: llu, credentials: .init(email: email, password: password), secrets: secrets)
    }

    // MARK: Polling and Alerts

    private func pollOnce() async -> TimeInterval {
        await syncConfig()
        reloadConfigIfChanged()
        let interval = config.polling.interval
        var delay = interval
        if source == nil { source = makeSource() }
        if let source {
            do {
                let snap = try await source.fetch()
                state.merge(snap.readings, now: Date())
                state.unit = config.displayUnit(patientUnit: snap.patientDefaults?.unit)
                state.sourceError = nil
                consecutiveFailures = 0
            } catch {
                consecutiveFailures += 1
                state.sourceError = String(describing: error)
                log.error("Poll failed: \(String(describing: error), privacy: .public)")
                if case GlucoseSourceError.rateLimited(let retryAfter) = error {
                    delay = max(retryAfter ?? 0, backoff(interval))
                } else {
                    delay = backoff(interval)
                }
            }
        } else {
            state.sourceError = "not signed in"
        }
        state.lastPoll = Date()
        state.delta = Delta.compute(Array(state.readings.suffix(12)))
        state.thresholds = config.thresholds
        state.staleAfterMinutes = config.display.staleAfterMinutes
        await evaluateAlerts(now: Date())
        await pushToWatches(now: Date())
        await pushLiveActivity(now: Date())
        saveStore()
        return delay
    }

    private func backoff(_ interval: TimeInterval) -> TimeInterval {
        min(interval * pow(2, Double(consecutiveFailures)), 300)
    }

    private func evaluateAlerts(now: Date) async {
        guard source != nil else { tracker = AlertTracker(); publishAlertState(now: now); return }
        let conditions = AlertEvaluator.evaluate(
            latest: state.latest, now: now, thresholds: config.thresholds,
            staleAfter: config.display.staleAfter, alerts: config.alerts)
        let fired = tracker.update(conditions, now: now, settings: config.alerts)
        publishAlertState(now: now)
        for kind in fired {
            log.notice("Alert \(kind.rawValue, privacy: .public) fired")
            let event = AlertEvent(kind: kind, reading: state.latest, delta: state.delta, unit: state.unit, firedAt: now)
            for name in config.alerts[kind]?.actions ?? [] {
                guard case .push(let push)? = config.actions[name] else { continue }
                await sendPush(event, push)
            }
        }
    }

    private func publishAlertState(now: Date) {
        state.firing = tracker.firing
        state.snoozedUntil = Dictionary(uniqueKeysWithValues: AlertKind.allCases.compactMap { kind in
            tracker.snoozeEnd(for: kind, now: now).map { (kind, $0) }
        })
    }

    private func sendPush(_ event: AlertEvent, _ push: PushActionConfig) async {
        var aps: [String: Any] = [
            "alert": ["title": AlertMessage.title(for: event), "body": AlertMessage.body(for: event)],
            "sound": "default",
            "category": "GLUCOBAR_ALERT",
            "thread-id": event.kind.rawValue,
        ]
        if push.timeSensitive || event.kind == .urgentLow { aps["interruption-level"] = "time-sensitive" }
        guard let payload = try? JSONSerialization.data(withJSONObject: ["aps": aps, "alert": event.kind.rawValue]) else { return }
        // Watches get Alert notifications mirrored from the iPhone, with its Snooze buttons.
        for device in devices where device.kind == .phone {
            do {
                try await apns.send(payload, to: device, collapseId: event.kind.rawValue)
                log.notice("Push \(event.kind.rawValue, privacy: .public) sent to \(device.name ?? "device", privacy: .public)")
            } catch APNsClient.Failure.unregistered(let reason) {
                log.notice("Forgetting device \(device.name ?? "?", privacy: .public): \(reason, privacy: .public)")
                devices.remove(device)
            } catch {
                log.error("Push failed: \(String(describing: error), privacy: .public)")
            }
        }
    }

    // MARK: Watch

    /// Sends the state to every Watch as a background push: at once when what it shows at a
    /// glance changed (range, Stale, Alerts, Snooze), otherwise for a new Reading at most every
    /// `WatchPush.minInterval`, since watchOS throttles background pushes.
    private func pushToWatches(now: Date, force: Bool = false) async {
        let watches = devices.filter { $0.kind == .watch }
        guard !watches.isEmpty, await apns.isConfigured else { return }
        let glance = WatchPush.glanceKey(state, now: now)
        let reading = state.latest?.timestamp
        if !force, let last = lastWatchPush {
            let glanceChanged = glance != last.glance
            let newReadingDue = reading != last.reading && now.timeIntervalSince(last.at) >= WatchPush.minInterval
            guard glanceChanged || newReadingDue else { return }
        }
        guard let payload = try? WatchPush.payload(state, now: now) else { return }
        lastWatchPush = (now, reading, glance)
        for device in watches {
            do {
                // Priority 5 is required for background pushes; a newer one replaces an undelivered one.
                try await apns.send(payload, to: device, pushType: "background", priority: 5,
                                    collapseId: "state", expiration: now.addingTimeInterval(30 * 60))
                log.notice("Watch state push sent")
            } catch APNsClient.Failure.unregistered(let reason) {
                log.notice("Forgetting device \(device.name ?? "?", privacy: .public): \(reason, privacy: .public)")
                devices.remove(device)
            } catch {
                log.error("Watch push failed: \(String(describing: error), privacy: .public)")
            }
        }
    }

    // MARK: Live Activity

    /// Keeps the iPhone's Live Activity current: updates the running one for each new Reading
    /// (high priority when what it shows at a glance changed or every few minutes, low otherwise),
    /// and starts a fresh one by push-to-start when there is none or it nears iOS' 8-hour limit.
    private func pushLiveActivity(now: Date, force: Bool = false) async {
        guard await apns.isConfigured, let glance = LiveGlance(state) else { return }
        let running = devices.filter { $0.kind == .liveActivity }
        let starters = devices.filter { $0.kind == .liveActivityStart }
        let fresh = running.filter { now.timeIntervalSince(liveActivitySince[$0.token] ?? now) < LiveActivityPush.maxAge }

        if fresh.isEmpty, !starters.isEmpty {
            // Each start makes a new Live Activity; if its token never arrives, don't pile them up.
            guard force || lastLiveStart.map({ now.timeIntervalSince($0) >= 2 * 3600 }) ?? true else { return }
            lastLiveStart = now
            for old in running { await sendLive(.end, glance, to: old, priority: 10, now: now); forget(old) }
            for starter in starters { await sendLive(.start, glance, to: starter, priority: 10, now: now) }
            log.notice("Live Activity start sent")
            return
        }
        guard !fresh.isEmpty else { return }
        let key = WatchPush.glanceKey(state, now: now)
        let reading = state.latest?.timestamp
        var high = force
        if let last = lastLiveUpdate {
            let glanceChanged = key != last.glance
            guard force || glanceChanged || reading != last.reading else { return }
            high = high || glanceChanged || now.timeIntervalSince(last.highAt) >= LiveActivityPush.highPriorityInterval
        } else {
            high = true
        }
        lastLiveUpdate = (now, high ? now : lastLiveUpdate?.highAt ?? now, reading, key)
        for device in fresh { await sendLive(.update, glance, to: device, priority: high ? 10 : 5, now: now) }
    }

    private func sendLive(_ event: LiveActivityPush.Event, _ glance: LiveGlance, to device: DeviceRegistration,
                          priority: Int, now: Date) async {
        guard let payload = try? LiveActivityPush.payload(event, glance: glance, now: now) else { return }
        do {
            try await apns.send(payload, to: device, pushType: "liveactivity", priority: priority)
            log.notice("Live Activity \(event.rawValue, privacy: .public) sent (priority \(priority, privacy: .public))")
        } catch APNsClient.Failure.unregistered(let reason) {
            log.notice("Forgetting Live Activity token: \(reason, privacy: .public)")
            forget(device)
        } catch {
            log.error("Live Activity \(event.rawValue, privacy: .public) failed: \(String(describing: error), privacy: .public)")
        }
    }

    private func forget(_ device: DeviceRegistration) {
        devices.remove(device)
        liveActivitySince[device.token] = nil
    }

    // MARK: HTTP API

    private func handle(_ request: HTTPServer.Request) async -> HTTPServer.Response {
        if request.method == "GET" && request.path == "/health" { return .status(200, "ok\n") }
        // Who asks and how: Funnel marks the requests it forwards from the internet.
        let via = request.headers["tailscale-funnel-request"] != nil ? "funnel" : "tailnet"
        let agent = String((request.headers["user-agent"] ?? "?").prefix(60))
        log.notice("\(request.method, privacy: .public) \(request.path, privacy: .public) via \(via, privacy: .public) from \(agent, privacy: .public)")
        guard let token, Self.constantTimeEqual(request.headers["authorization"] ?? "", "Bearer \(token)") else {
            return .status(401)
        }
        switch (request.method, request.path) {
        case ("GET", "/state"):
            publishAlertState(now: Date())
            return encode(state)
        case ("POST", "/snooze"):
            guard let body = try? RelayAPI.decoder.decode(SnoozeRequest.self, from: request.body),
                  (1...24 * 60).contains(body.minutes) else { return .status(400, "minutes 1...1440") }
            tracker.snoozeAll(until: Date().addingTimeInterval(TimeInterval(body.minutes * 60)))
            publishAlertState(now: Date())
            log.notice("Snoozed \(body.minutes, privacy: .public) min: \(self.tracker.firing.map(\.rawValue).joined(separator: ","), privacy: .public)")
            await pushToWatches(now: Date())
            await pushLiveActivity(now: Date(), force: true)
            return encode(state)
        case ("POST", "/test-push"):
            // Sends a test Push Action (marked "(test)") to every registered Device.
            let event = AlertEvent(kind: .low, reading: state.latest, delta: state.delta, unit: state.unit,
                                   firedAt: Date(), isTest: true)
            await sendPush(event, PushActionConfig())
            return .status(204)
        case ("POST", "/devices"):
            guard let device = try? RelayAPI.decoder.decode(DeviceRegistration.self, from: request.body),
                  device.token.count >= 32, device.token.allSatisfy(\.isHexDigit) else { return .status(400) }
            devices = devices.filter { $0.token != device.token }
            if device.kind == .liveActivity {
                // One running Live Activity per iPhone: a new one replaces the old.
                for old in devices where old.kind == .liveActivity && old.name == device.name { forget(old) }
                liveActivitySince[device.token] = Date()
            }
            devices.insert(device)
            saveStore()
            log.notice("Device registered: \(device.name ?? "?", privacy: .public) (\(device.kind.rawValue, privacy: .public), \(device.environment.rawValue, privacy: .public))")
            if device.kind == .watch { await pushToWatches(now: Date(), force: true) }
            if device.kind == .liveActivity { lastLiveStart = nil; await pushLiveActivity(now: Date(), force: true) }
            return .status(204)
        case ("POST", "/devices/remove"):
            guard let removal = try? RelayAPI.decoder.decode(DeviceRemoval.self, from: request.body) else { return .status(400) }
            for device in devices where device.token == removal.token { forget(device) }
            saveStore()
            return .status(204)
        default:
            return .status(404)
        }
    }

    /// Compares without leaking how much matched through timing (the Relay may be public).
    static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        guard x.count == y.count else { return false }
        return zip(x, y).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    private func encode<T: Encodable>(_ value: T) -> HTTPServer.Response {
        (try? RelayAPI.encoder.encode(value)).map(HTTPServer.Response.json) ?? .status(500)
    }
}
