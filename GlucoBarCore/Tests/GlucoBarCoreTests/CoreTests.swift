import Foundation
import Testing
@testable import GlucoBarCore

private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
private func reading(_ mg: Double, minutesAgo: Double = 0, trend: Trend? = .flat) -> Reading {
    Reading(glucose: Glucose(mgPerDL: mg), timestamp: t0.addingTimeInterval(-minutesAgo * 60), trend: trend)
}

@Suite struct GlucoseTests {
    @Test func unitConversionAndFormatting() {
        let g = Glucose(mgPerDL: 124)
        #expect(g.formatted(in: .mgPerDL) == "124")
        #expect(g.formatted(in: .mmolPerL) == "6.9")
        #expect(abs(Glucose(mmolPerL: 5.5).mgPerDL - 99.1) < 0.1)
    }

    @Test func staleness() {
        let r = reading(100, minutesAgo: 16)
        #expect(r.isStale(now: t0, threshold: 15 * 60))
        #expect(!reading(100, minutesAgo: 14).isStale(now: t0, threshold: 15 * 60))
    }
}

@Suite struct DeltaTests {
    @Test func overFiveMinutes() {
        let rs = (0...10).map { reading(100 + Double(10 - $0), minutesAgo: Double($0)) }
        #expect(Delta.compute(rs)?.mgPerDL == 5)
    }

    @Test func nilWithoutComparableReading() {
        #expect(Delta.compute([reading(100)]) == nil)
        #expect(Delta.compute([reading(100), reading(90, minutesAgo: 30)]) == nil)
    }

    @Test func formatting() {
        #expect(Delta.formatted(Glucose(mgPerDL: 6), in: .mgPerDL) == "+6")
        #expect(Delta.formatted(Glucose(mgPerDL: -8), in: .mgPerDL) == "−8")
        #expect(Delta.formatted(Glucose(mgPerDL: 0.2), in: .mgPerDL) == "±0")
    }
}

@Suite struct AlertEvaluatorTests {
    let th = Thresholds()
    let ungated: [AlertKind: AlertSettings] = AlertSettings.defaults.mapValues {
        var s = $0; s.onlyWithFastTrend = false; return s
    }

    func eval(_ r: Reading?, _ alerts: [AlertKind: AlertSettings]) -> AlertConditions {
        AlertEvaluator.evaluate(latest: r, now: t0, thresholds: th, staleAfter: 15 * 60, alerts: alerts)
    }

    @Test func ranges() {
        #expect(eval(reading(100), ungated) == AlertConditions(active: []))
        #expect(eval(reading(65), ungated) == AlertConditions(active: [.low]))
        #expect(eval(reading(50), ungated) == AlertConditions(active: [.urgentLow]))
        #expect(eval(reading(200), ungated) == AlertConditions(active: [.high]))
    }

    @Test func fastTrendAloneRaisesNothing() {
        #expect(eval(reading(100, trend: .risingFast), ungated).active.isEmpty)
        #expect(eval(reading(100, trend: .fallingFast), ungated).active.isEmpty)
    }

    @Test func lowIsGatedOnFallingFastByDefault() {
        let d = AlertSettings.defaults
        #expect(eval(reading(65, trend: .flat), d) == AlertConditions(active: [.low], blocked: [.low]))
        #expect(eval(reading(65, trend: .falling), d) == AlertConditions(active: [.low], blocked: [.low]))
        #expect(eval(reading(65, trend: .fallingFast), d) == AlertConditions(active: [.low]))
    }

    @Test func highGateUsesRisingFast() {
        var s = ungated
        s[.high]?.onlyWithFastTrend = true
        #expect(eval(reading(200, trend: .rising), s).blocked == [.high])
        #expect(eval(reading(200, trend: .risingFast), s).blocked.isEmpty)
        #expect(eval(reading(200, trend: .flat), AlertSettings.defaults).blocked.isEmpty) // High ungated by default
    }

    @Test func urgentLowIsNeverGated() {
        var s = AlertSettings.defaults
        s[.urgentLow]?.onlyWithFastTrend = true
        #expect(eval(reading(50, trend: .flat), s) == AlertConditions(active: [.urgentLow]))
    }

    @Test func staleOrMissingIsOnlySignalLoss() {
        #expect(eval(nil, ungated) == AlertConditions(active: [.signalLoss]))
        #expect(eval(reading(40, minutesAgo: 20), ungated) == AlertConditions(active: [.signalLoss]))
    }

    @Test func seedingHappensOnce() {
        var t = Thresholds()
        t.seedIfNeeded(from: PatientDefaults(low: Glucose(mgPerDL: 80)))
        #expect(t.low.mgPerDL == 80)
        t.low = Glucose(mgPerDL: 75)
        t.seedIfNeeded(from: PatientDefaults(low: Glucose(mgPerDL: 80)))
        #expect(t.low.mgPerDL == 75)
    }
}

@Suite struct AlertTrackerTests {
    let settings = AlertSettings.defaults // low repeats every 15 min, Signal Loss every 60
    let low = AlertConditions(active: [.low])
    let lowBlocked = AlertConditions(active: [.low], blocked: [.low])
    let none = AlertConditions(active: [])

    @Test func firesThenRepeatsThenClears() {
        var tr = AlertTracker()
        #expect(tr.update(low, now: t0, settings: settings) == [.low])
        #expect(tr.update(low, now: t0 + 10 * 60, settings: settings) == [])
        #expect(tr.update(low, now: t0 + 15 * 60, settings: settings) == [.low])
        #expect(tr.update(none, now: t0 + 16 * 60, settings: settings) == [])
        #expect(tr.firing.isEmpty)
        #expect(tr.update(low, now: t0 + 17 * 60, settings: settings) == [.low])
    }

    @Test func gateHoldsFiringButKeepsTheEpisode() {
        var tr = AlertTracker()
        // Hovering below Low with a flat trend: no alerts.
        #expect(tr.update(lowBlocked, now: t0, settings: settings) == [])
        #expect(tr.update(lowBlocked, now: t0 + 30 * 60, settings: settings) == [])
        #expect(tr.firing.isEmpty)
        // Starts falling fast: fires.
        #expect(tr.update(low, now: t0 + 31 * 60, settings: settings) == [.low])
        // Trend flickers falling ↔ falling fast: no re-alert before the repeat interval.
        #expect(tr.update(lowBlocked, now: t0 + 32 * 60, settings: settings) == [])
        #expect(tr.update(low, now: t0 + 33 * 60, settings: settings) == [])
        #expect(tr.update(low, now: t0 + 46 * 60, settings: settings) == [.low])
    }

    @Test func snoozeSkipsRepeatsUntilItEnds() {
        var tr = AlertTracker()
        _ = tr.update(low, now: t0, settings: settings)
        tr.snoozeAll(until: t0 + 30 * 60)
        #expect(tr.snoozeEnd(for: .low, now: t0 + 20 * 60) == t0 + 30 * 60)
        #expect(tr.snoozeEnd(for: .high, now: t0 + 20 * 60) == nil)
        #expect(tr.update(low, now: t0 + 20 * 60, settings: settings) == [])
        #expect(tr.snoozeEnd(for: .low, now: t0 + 30 * 60) == nil)
        #expect(tr.update(low, now: t0 + 31 * 60, settings: settings) == [.low])
    }

    @Test func signalLossRepeatsHourlyAndRespectsWakeSuppression() {
        var tr = AlertTracker()
        let lost = AlertConditions(active: [.signalLoss])
        tr.suppress(.signalLoss, until: t0 + 120)
        #expect(tr.update(lost, now: t0, settings: settings) == [])
        #expect(tr.update(lost, now: t0 + 121, settings: settings) == [.signalLoss])
        #expect(tr.update(lost, now: t0 + 121 + 59 * 60, settings: settings) == [])
        #expect(tr.update(lost, now: t0 + 121 + 60 * 60, settings: settings) == [.signalLoss])
    }

    @Test func disabledAlertNeverFires() {
        var s = settings
        s[.high]?.enabled = false
        var tr = AlertTracker()
        #expect(tr.update(AlertConditions(active: [.high]), now: t0, settings: s) == [])
    }
}

@Suite struct ConfigTests {
    @Test func roundTripsThroughFile() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ConfigStore(url: dir.appendingPathComponent("config.json"))

        var config = try store.loadOrCreate()
        #expect(config == GlucoBarConfig())
        config.display.showTrend = true
        config.actions["tg"] = .telegram(TelegramActionConfig(chatId: "42"))
        config.alerts[.urgentLow]?.actions.append("tg")
        try store.save(config)
        #expect(try store.loadOrCreate() == config)
    }

    @Test func savesThroughSymlinkWithoutReplacingIt() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let synced = dir.appendingPathComponent("cloud/GlucoBar/config.json")
        let link = dir.appendingPathComponent("local/config.json")
        try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: synced) // dangling at first

        let store = ConfigStore(url: link)
        #expect(store.fileURL.path == synced.standardizedFileURL.path)
        var config = try store.loadOrCreate() // creates the target, not a file at the link
        config.debugLogging = true
        try store.save(config)

        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == synced.path)
        #expect(try JSONDecoder().decode(GlucoBarConfig.self, from: Data(contentsOf: synced)).debugLogging)
    }

    @Test func partialFileFallsBackToDefaults() throws {
        let json = #"{"display": {"showDelta": true}, "polling": {"intervalSeconds": 10}}"#
        let config = try JSONDecoder().decode(GlucoBarConfig.self, from: Data(json.utf8))
        #expect(config.display.showDelta)
        #expect(config.display.staleAfterMinutes == 15)
        #expect(config.polling.interval == 60) // clamped
        #expect(!config.debugLogging)
        #expect(config.alerts == AlertSettings.defaults)
    }

    @Test func retiredAlertKindsInOldFilesAreIgnored() throws {
        let json = #"{"alerts": {"fastRise": {"repeatMinutes": 15}, "low": {"repeatMinutes": 10, "actions": ["x"]}}}"#
        let config = try JSONDecoder().decode(GlucoBarConfig.self, from: Data(json.utf8))
        #expect(config.alerts.keys.sorted { $0.rawValue < $1.rawValue } == [.low])
        #expect(config.alerts[.low]?.onlyWithFastTrend == false) // absent in file → off
    }

    @Test func alertsEncodeAsObjectKeyedByKind() throws {
        let data = try JSONEncoder().encode(GlucoBarConfig())
        let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        #expect((obj?["alerts"] as? [String: Any])?["urgentLow"] != nil)
    }
}

@Suite struct RemoteActionTests {
    @Test func telegramText() {
        let event = AlertEvent(kind: .urgentLow, reading: reading(52, trend: .falling),
                               delta: Glucose(mgPerDL: -8), unit: .mgPerDL, firedAt: t0)
        let text = TelegramMessage.text(for: event, timeZone: TimeZone(identifier: "UTC")!)
        #expect(text == "🚨 Urgent Low: 52 mg/dL ↘ (−8) at 08:00")
    }

    @Test func ntfyPublishesJSONToServerRoot() async throws {
        let t = FakeTransport()
        t.on("POST ntfy.example.com", (200, "{}", [:]))
        let secrets = MemorySecrets()
        try secrets.setSecret("tk_abc", named: "ntfy.token")
        let config = NtfyActionConfig(server: "https://ntfy.example.com", topic: "gb-x7", tokenSecret: "ntfy.token")
        let event = AlertEvent(kind: .urgentLow, reading: reading(52, trend: .falling),
                               delta: Glucose(mgPerDL: -8), unit: .mgPerDL, firedAt: t0)

        try await NtfyPerformer(config: config, secrets: secrets, transport: t).perform(event)

        let request = try #require(t.requests.first)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer tk_abc")
        let sent = try JSONDecoder().decode(NtfyMessage.self, from: try #require(request.httpBody))
        #expect(sent.topic == "gb-x7")
        #expect(sent.title == "Urgent Low")
        #expect(sent.message.hasPrefix("52 mg/dL ↘ (−8) at "))
        #expect(sent.priority == 5)
    }

    @Test func testSendsAreLabelled() {
        let event = AlertEvent(kind: .high, reading: reading(250), delta: nil, unit: .mgPerDL, firedAt: t0, isTest: true)
        #expect(NtfyMessage(topic: "t", event: event).title == "High (test)")
        #expect(WebhookPayload(event).state == "test")
        #expect(WebhookPayload(AlertEvent(kind: .high, reading: nil, delta: nil, unit: .mgPerDL, firedAt: t0)).state == "firing")
    }

    @Test func ntfyErrorsSurface() async throws {
        let t = FakeTransport()
        t.on("POST ntfy.sh", (429, #"{"error":"limit reached"}"#, [:]))
        let event = AlertEvent(kind: .signalLoss, reading: nil, delta: nil, unit: .mgPerDL, firedAt: t0)
        let ntfy = NtfyPerformer(config: NtfyActionConfig(topic: "t"), secrets: MemorySecrets(), transport: t)
        await #expect(throws: ActionError.httpStatus(429, #"{"error":"limit reached"}"#)) { try await ntfy.perform(event) }
        #expect(t.requests.first?.value(forHTTPHeaderField: "Authorization") == nil)

        let missing = NtfyPerformer(config: NtfyActionConfig(topic: "t", tokenSecret: "nope"), secrets: MemorySecrets(), transport: t)
        await #expect(throws: ActionError.missingSecret("nope")) { try await missing.perform(event) }
    }

    @Test func ntfyConfigDefaultsServer() throws {
        let json = #"{"actions": {"phone": {"type": "ntfy", "topic": "gb-x7"}}}"#
        let config = try JSONDecoder().decode(GlucoBarConfig.self, from: Data(json.utf8))
        #expect(config.actions["phone"] == .ntfy(NtfyActionConfig(server: "https://ntfy.sh", topic: "gb-x7")))
    }

    @Test func webhookPostsFixedPayload() async throws {
        let t = FakeTransport()
        t.on("POST hooks.example.com/glucose", (204, "", [:]))
        let event = AlertEvent(kind: .high, reading: reading(250, trend: .risingFast),
                               delta: Glucose(mgPerDL: 12), unit: .mgPerDL, firedAt: t0)
        try await WebhookPerformer(config: WebhookActionConfig(url: "https://hooks.example.com/glucose"),
                                   secrets: MemorySecrets(), transport: t).perform(event)
        let body = try JSONSerialization.jsonObject(with: try #require(t.requests.first?.httpBody)) as? [String: Any]
        #expect(body?["alert"] as? String == "high")
        #expect(body?["value_mgdl"] as? Double == 250)
        #expect(body?["timestamp"] as? String == "2027-01-15T08:00:00Z")
    }

    @Test func lluTrendMapping() {
        #expect(LibreLinkUpSource.trend(fromArrow: 1) == .fallingFast)
        #expect(LibreLinkUpSource.trend(fromArrow: 5) == .risingFast)
        #expect(LibreLinkUpSource.trend(fromArrow: 0) == nil)
    }
}

/// An in-memory cloud copy that rejects saves based on a stale fetch, like CloudKit does.
private actor FakeCloud: ConfigCloud {
    private(set) var stored: CloudConfig?
    private(set) var saves = 0
    private var version = 0
    /// Simulates another device saving between this device's fetch and save.
    var interleave: CloudConfig?

    init(_ stored: CloudConfig? = nil) {
        self.stored = stored.map { CloudConfig(json: $0.json, editedAt: $0.editedAt, tag: "0") }
    }

    func fetch() async throws -> CloudConfig? { stored }

    func save(_ json: Data, editedAt: Date, replacing: CloudConfig?) async throws {
        if let other = interleave {
            interleave = nil
            put(other)
            throw ConfigCloudConflict()
        }
        guard replacing?.tag == stored?.tag else { throw ConfigCloudConflict() }
        put(CloudConfig(json: json, editedAt: editedAt))
        saves += 1
    }

    func setInterleave(_ c: CloudConfig) { interleave = c }

    private func put(_ c: CloudConfig) {
        version += 1
        stored = CloudConfig(json: c.json, editedAt: c.editedAt, tag: "\(version)")
    }
}

@Suite struct ConfigSyncTests {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var file: URL { dir.appendingPathComponent("config.json") }

    private func json(_ c: GlucoBarConfig) throws -> Data { try JSONEncoder().encode(c) }
    private func write(_ c: GlucoBarConfig, modified: Date = Date()) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try json(c).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: file.path)
    }
    private func local() throws -> GlucoBarConfig { try ConfigStore(url: file).loadOrCreate() }
    private func decode(_ c: CloudConfig?) throws -> GlucoBarConfig? {
        try c.map { try JSONDecoder().decode(GlucoBarConfig.self, from: $0.json) }
    }
    private var mine: GlucoBarConfig { var c = GlucoBarConfig(); c.libreLinkUp.email = "me@example.com"; return c }
    private var theirs: GlucoBarConfig { var c = GlucoBarConfig(); c.polling.intervalSeconds = 120; return c }

    @Test func firstDeviceUploadsItsSettings() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        try write(mine)
        let cloud = FakeCloud()
        let syncer = ConfigSyncer(fileURL: file, cloud: cloud)
        #expect(try await syncer.sync() == .pushed)
        #expect(try await decode(cloud.stored) == mine)
        #expect(try await syncer.sync() == .unchanged)
    }

    @Test func defaultsAreNeverUploaded() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        try write(GlucoBarConfig())
        let cloud = FakeCloud()
        #expect(try await ConfigSyncer(fileURL: file, cloud: cloud).sync() == .nothingToSync)
        #expect(await cloud.stored == nil)
    }

    @Test func newDeviceTakesTheCloudCopy() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        try write(GlucoBarConfig())
        let cloud = FakeCloud(CloudConfig(json: try json(theirs), editedAt: .distantPast))
        #expect(try await ConfigSyncer(fileURL: file, cloud: cloud).sync() == .pulled)
        #expect(try local() == theirs)
    }

    @Test func missingLocalFileComesFromTheCloud() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let cloud = FakeCloud(CloudConfig(json: try json(mine), editedAt: Date()))
        #expect(try await ConfigSyncer(fileURL: file, cloud: cloud).sync() == .pulled)
        #expect(try local() == mine)
    }

    @Test func enablingWithPreferLocalReplacesTheCloudCopy() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        try write(mine, modified: .distantPast)
        let cloud = FakeCloud(CloudConfig(json: try json(theirs), editedAt: Date()))
        let syncer = ConfigSyncer(fileURL: file, cloud: cloud)
        try syncer.enable(preferLocal: true)
        #expect(try await syncer.sync() == .pushed)
        #expect(try await decode(cloud.stored) == mine)
    }

    @Test func oneSidedChangesFlowBothWays() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        try write(mine)
        let cloud = FakeCloud()
        let syncer = ConfigSyncer(fileURL: file, cloud: cloud)
        try await syncer.sync()

        // Edited here (even if the file's clock is older than the cloud's): goes up.
        var edited = mine; edited.display.showAge = true
        try write(edited, modified: .distantPast)
        #expect(try await syncer.sync() == .pushed)

        // Edited elsewhere: comes down.
        let other = ConfigSyncer(fileURL: dir.appendingPathComponent("other/config.json"), cloud: cloud)
        try await other.sync()
        var remote = edited; remote.debugLogging = true
        try FileManager.default.createDirectory(at: other.fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try json(remote).write(to: other.fileURL)
        #expect(try await other.sync() == .pushed)
        #expect(try await syncer.sync() == .pulled)
        #expect(try local() == remote)
    }

    @Test func bothChangedTheLaterEditWins() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        try write(mine)
        let cloud = FakeCloud()
        let syncer = ConfigSyncer(fileURL: file, cloud: cloud)
        try await syncer.sync()

        var offline = mine; offline.display.showAge = true
        try write(offline, modified: Date().addingTimeInterval(60))
        var remote = mine; remote.debugLogging = true
        try await cloud.setInterleave(CloudConfig(json: json(remote), editedAt: Date()))
        // The save meets the other device's change: decided again, and the later local edit wins.
        #expect(try await syncer.sync() == .pushed)
        #expect(try await decode(cloud.stored) == offline)

        try await cloud.setInterleave(CloudConfig(json: json(remote), editedAt: Date().addingTimeInterval(120)))
        var older = offline; older.polling.intervalSeconds = 300
        try write(older, modified: Date().addingTimeInterval(90))
        #expect(try await syncer.sync() == .pulled)
        #expect(try local() == remote)
    }

    @Test func offlineEditsGoUpWhenTheCloudIsBack() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        struct Offline: ConfigCloud {
            struct Down: Error {}
            func fetch() async throws -> CloudConfig? { throw Down() }
            func save(_: Data, editedAt _: Date, replacing _: CloudConfig?) async throws { throw Down() }
        }
        try write(mine)
        let cloud = FakeCloud()
        try await ConfigSyncer(fileURL: file, cloud: cloud).sync()

        var edited = mine; edited.display.showAge = true
        try write(edited)
        await #expect(throws: Offline.Down.self) { try await ConfigSyncer(fileURL: file, cloud: Offline()).sync() }
        #expect(try local() == edited) // still readable, nothing lost
        #expect(try await ConfigSyncer(fileURL: file, cloud: cloud).sync() == .pushed)
        #expect(try await decode(cloud.stored) == edited)
    }

    @Test func brokenLocalFileIsNeitherUploadedNorOverwritten() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("{ not json".utf8).write(to: file)
        let cloud = FakeCloud(CloudConfig(json: try json(theirs), editedAt: Date()))
        await #expect(throws: (any Error).self) { try await ConfigSyncer(fileURL: file, cloud: cloud).sync() }
        #expect(try String(contentsOf: file, encoding: .utf8) == "{ not json")
    }

    @Test func disabledDoesNothing() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        try write(mine)
        let cloud = FakeCloud()
        let syncer = ConfigSyncer(fileURL: file, cloud: cloud)
        try syncer.disable()
        #expect(!syncer.isEnabled)
        #expect(try await syncer.sync() == .unchanged)
        #expect(await cloud.stored == nil)
    }

    @Test func pullKeepsFieldsThisBuildDoesNotKnow() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let newer = Data(#"{"version":1,"fromANewerBuild":true}"#.utf8)
        let cloud = FakeCloud(CloudConfig(json: newer, editedAt: Date()))
        #expect(try await ConfigSyncer(fileURL: file, cloud: cloud).sync() == .pulled)
        #expect(try Data(contentsOf: file) == newer)
    }
}

@Suite struct LegacySettingsSyncTests {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var local: URL { dir.appendingPathComponent("mac/.config/glucobar/config.json") }
    var sync: LegacySettingsSync {
        LegacySettingsSync(localURL: local, cloudRoot: dir.appendingPathComponent("container"),
                           legacyRoot: dir.appendingPathComponent("CloudDocs"))
    }

    private func link(to target: URL, content: GlucoBarConfig?) throws {
        if let content {
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(content).write(to: target)
        }
        try FileManager.default.createDirectory(at: local.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: local, withDestinationURL: target)
    }

    @Test func containerLinkBecomesAPlainCopy() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        var mine = GlucoBarConfig(); mine.polling.intervalSeconds = 90
        try link(to: sync.cloudURL, content: mine)
        #expect(sync.isLinked)
        #expect(try sync.unlink())
        #expect(!sync.isLinked)
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: local.path)) == nil)
        #expect(try ConfigStore(url: local).loadOrCreate() == mine)
        #expect(FileManager.default.fileExists(atPath: sync.cloudURL.path)) // other devices keep theirs
    }

    @Test func oldestICloudDriveLinkToo() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        try link(to: sync.legacyURL, content: GlucoBarConfig())
        #expect(try sync.unlink())
        #expect(FileManager.default.fileExists(atPath: local.path))
    }

    @Test func danglingLinkIsRemoved() throws {
        // iCloud Drive turned off: macOS deleted the container's files.
        defer { try? FileManager.default.removeItem(at: dir) }
        try link(to: sync.cloudURL, content: nil)
        #expect(try sync.unlink())
        #expect(!FileManager.default.fileExists(atPath: local.path))
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: local.path)) == nil)
    }

    @Test func plainFileIsLeftAlone() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: local.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(GlucoBarConfig()).write(to: local)
        #expect(try !sync.unlink())
        #expect(FileManager.default.fileExists(atPath: local.path))
    }
}

@Suite struct WatchPushTests {
    private func state(minutes: Int) -> RelayState {
        RelayState(readings: (0..<minutes).reversed().map { reading(100 + Double($0 % 50), minutesAgo: Double($0)) },
                   firing: [.high], snoozedUntil: [.high: t0.addingTimeInterval(900)],
                   sourceError: String(repeating: "x", count: 500))
    }

    @Test func payloadFitsAPNsAndRoundTrips() throws {
        let full = state(minutes: 24 * 60)
        let data = try WatchPush.payload(full, now: t0)
        #expect(data.count < 3500)
        let userInfo = try #require(try JSONSerialization.jsonObject(with: data) as? [AnyHashable: Any])
        let back = try #require(WatchPush.state(from: userInfo))
        #expect(back.latest == full.latest)
        #expect(back.readings.count <= 25)
        #expect(back.firing == [.high])
        #expect(back.snoozedUntil[.high] == full.snoozedUntil[.high])
    }

    @Test func compactingKeepsAStaleLatestReading() {
        let old = RelayState(readings: [reading(90, minutesAgo: 600)])
        #expect(old.compacted(now: t0).readings.count == 1)
    }

    @Test func registrationsWithoutKindArePhones() throws {
        let json = Data(#"{"token":"abcd","environment":"sandbox"}"#.utf8)
        let device = try RelayAPI.decoder.decode(DeviceRegistration.self, from: json)
        #expect(device.kind == .phone)
        #expect(device.apnsTopic(phoneTopic: "dev.moti.glucobar") == "dev.moti.glucobar")
        var watch = device
        watch.kind = .watch
        #expect(watch.apnsTopic(phoneTopic: "dev.moti.glucobar") == "dev.moti.glucobar.watchkitapp")
    }

    @Test func glanceKeyChangesWithRange() {
        var s = RelayState(readings: [reading(100)])
        let inRange = WatchPush.glanceKey(s, now: t0)
        s.readings = [reading(200)]
        #expect(WatchPush.glanceKey(s, now: t0) != inRange)
    }
}

@Suite struct LiveActivityPushTests {
    @Test func contentStateRoundTripsThroughActivityKitsDecoder() throws {
        let state = RelayState(readings: [reading(200)], delta: Glucose(mgPerDL: 4),
                               firing: [.high, .low], snoozedUntil: [.low: t0.addingTimeInterval(600)])
        let glance = try #require(LiveGlance(state))
        #expect(glance.range == .high)
        #expect(glance.alerting == [.high])
        let data = try LiveActivityPush.payload(.update, glance: glance, now: t0)
        let aps = try #require((try JSONSerialization.jsonObject(with: data) as? [String: Any])?["aps"] as? [String: Any])
        #expect(aps["event"] as? String == "update")
        #expect(aps["stale-date"] as? Int == Int(t0.timeIntervalSince1970) + 15 * 60)
        let content = try JSONSerialization.data(withJSONObject: try #require(aps["content-state"]))
        #expect(try JSONDecoder().decode(LiveGlance.self, from: content) == glance)
    }

    @Test func startCarriesAttributesAndAlert() throws {
        let glance = try #require(LiveGlance(RelayState(readings: [reading(100)])))
        let data = try LiveActivityPush.payload(.start, glance: glance, now: t0)
        let aps = try #require((try JSONSerialization.jsonObject(with: data) as? [String: Any])?["aps"] as? [String: Any])
        #expect(aps["attributes-type"] as? String == LiveActivityPush.attributesType)
        #expect(aps["alert"] != nil)
        #expect(data.count < 4096)
    }

    @Test func topics() {
        let d = DeviceRegistration(token: "ab", environment: .sandbox, kind: .liveActivity)
        #expect(d.apnsTopic(phoneTopic: "dev.moti.glucobar") == "dev.moti.glucobar.push-type.liveactivity")
    }

    @Test func publicURLIsPreferred() throws {
        var relay = RelayConfig(url: "http://peold:8787")
        #expect(relay.preferredURL == "http://peold:8787")
        relay.publicURL = "https://peold.example.ts.net"
        #expect(relay.preferredURL == "https://peold.example.ts.net")
        let back = try JSONDecoder().decode(RelayConfig.self, from: JSONEncoder().encode(relay))
        #expect(back.publicURL == relay.publicURL)
    }
}
