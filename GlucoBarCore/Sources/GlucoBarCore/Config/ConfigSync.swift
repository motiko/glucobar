import Foundation

/// The synced copy of config.json as the cloud holds it (docs/adr/0006).
public struct CloudConfig: Sendable, Equatable {
    /// The file's bytes, exactly as the device that saved it wrote them.
    public var json: Data
    /// When that file was last changed on its device; the later edit wins a conflict.
    public var editedAt: Date
    /// The cloud's version tag, handed back on save to detect a concurrent change.
    public var tag: String?

    public init(json: Data, editedAt: Date, tag: String? = nil) {
        self.json = json
        self.editedAt = editedAt
        self.tag = tag
    }
}

/// Where the synced config lives (CloudKit on Apple platforms, a fake in tests).
public protocol ConfigCloud: Sendable {
    /// The synced config, or nil if no device has saved one yet.
    func fetch() async throws -> CloudConfig?
    /// Saves `json`. `replacing` is what `fetch` returned (nil: no copy yet); throws
    /// `ConfigCloudConflict` if the cloud copy changed since.
    func save(_ json: Data, editedAt: Date, replacing: CloudConfig?) async throws
}

public struct ConfigCloudConflict: Error {
    public init() {}
}

/// What a device remembers between syncs, kept beside its config.json.
public struct ConfigSyncState: Codable, Sendable, Equatable {
    public var enabled = true
    /// The config both sides agreed on at the last sync; tells which side changed since.
    public var lastSynced: GlucoBarConfig?

    public init(enabled: Bool = true, lastSynced: GlucoBarConfig? = nil) {
        self.enabled = enabled
        self.lastSynced = lastSynced
    }
}

/// Keeps a device's own config.json and the cloud copy in step. The local file is always the
/// one GlucoBar reads and writes, so it keeps working, signed in, while iCloud is unavailable;
/// changes made meanwhile go up once it's back.
///
/// Per sync: if only one side changed since the last sync, it wins; if both did, the later edit
/// wins. A device that has never synced takes the cloud copy (or its own, if `preferLocal`).
/// Untouched defaults are never uploaded, so a fresh or reset device can't wipe the shared settings.
public struct ConfigSyncer: Sendable {
    public enum Outcome: Equatable, Sendable {
        case unchanged
        /// This device's file went up.
        case pushed
        /// The cloud copy replaced this device's file.
        case pulled
        /// Nothing to sync yet (no cloud copy, and this device has only defaults).
        case nothingToSync
    }

    public let fileURL: URL
    public let stateURL: URL
    public let cloud: any ConfigCloud

    public init(fileURL: URL, stateURL: URL? = nil, cloud: any ConfigCloud) {
        self.fileURL = fileURL
        self.stateURL = stateURL ?? Self.stateURL(for: fileURL)
        self.cloud = cloud
    }

    /// `config.sync.json` beside `config.json`.
    public static func stateURL(for fileURL: URL) -> URL {
        fileURL.deletingPathExtension().appendingPathExtension("sync.json")
    }

    public func loadState() -> ConfigSyncState? {
        guard let data = try? Data(contentsOf: stateURL) else { return nil }
        return try? JSONDecoder().decode(ConfigSyncState.self, from: data)
    }

    public func saveState(_ state: ConfigSyncState) throws {
        try FileManager.default.createDirectory(at: stateURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(state).write(to: stateURL, options: .atomic)
    }

    /// Turns syncing on. `preferLocal`: on the first sync this device's settings replace the cloud
    /// copy; otherwise the cloud copy replaces this device's.
    public func enable(preferLocal: Bool) throws {
        try saveState(ConfigSyncState(enabled: true, lastSynced: preferLocal ? Self.forceLocal : nil))
    }

    public func disable() throws {
        var state = loadState() ?? ConfigSyncState()
        state.enabled = false
        state.lastSynced = nil
        try saveState(state)
    }

    /// Explicitly turned on (the Mac app's setting). `sync()` itself also runs with no state file
    /// at all, which is how the Relay and the iPhone app, which always sync, use it.
    public var isEnabled: Bool { loadState()?.enabled == true }

    /// Marker for "first sync, keep this device's settings": a lastSynced no real file can equal.
    static let forceLocal: GlucoBarConfig = {
        var c = GlucoBarConfig()
        c.version = -1
        return c
    }()

    @discardableResult
    public func sync() async throws -> Outcome {
        do {
            return try await syncOnce()
        } catch is ConfigCloudConflict {
            return try await syncOnce() // another device saved in between: decide again
        }
    }

    private func syncOnce() async throws -> Outcome {
        var state = loadState() ?? ConfigSyncState()
        guard state.enabled else { return .unchanged }
        let local = try readLocal()
        let remote = try await cloud.fetch()
        let remoteConfig = try remote.map { try JSONDecoder().decode(GlucoBarConfig.self, from: $0.json) }

        let outcome: Outcome
        switch (local, remote, remoteConfig) {
        case (nil, nil, _):
            outcome = .nothingToSync
        case (let local?, nil, _):
            guard local.config != GlucoBarConfig() else { return .nothingToSync }
            try await cloud.save(local.data, editedAt: local.modified, replacing: nil)
            state.lastSynced = local.config
            outcome = .pushed
        case (nil, let remote?, let remoteConfig?):
            try writeLocal(remote.json)
            state.lastSynced = remoteConfig
            outcome = .pulled
        case (let local?, let remote?, let remoteConfig?):
            if local.config == remoteConfig {
                guard state.lastSynced != local.config else { return .unchanged }
                state.lastSynced = local.config
                outcome = .unchanged
            } else if Self.localWins(local: local, remote: remote, remoteConfig: remoteConfig, lastSynced: state.lastSynced) {
                try await cloud.save(local.data, editedAt: local.modified, replacing: remote)
                state.lastSynced = local.config
                outcome = .pushed
            } else {
                try writeLocal(remote.json)
                state.lastSynced = remoteConfig
                outcome = .pulled
            }
        case (_, .some, nil):
            preconditionFailure("remoteConfig is decoded from remote")
        }
        try saveState(state)
        return outcome
    }

    private static func localWins(local: Local, remote: CloudConfig, remoteConfig: GlucoBarConfig, lastSynced: GlucoBarConfig?) -> Bool {
        guard let lastSynced else { return false } // never synced: take the cloud's
        if lastSynced == forceLocal { return true }
        let localChanged = local.config != lastSynced
        let remoteChanged = remoteConfig != lastSynced
        switch (localChanged, remoteChanged) {
        case (true, false): return true
        case (false, _): return false
        case (true, true): return local.modified > remote.editedAt
        }
    }

    private struct Local {
        var data: Data
        var config: GlucoBarConfig
        var modified: Date
    }

    /// The local file, or nil if it doesn't exist. Throws if it can't be parsed: a broken hand
    /// edit must neither go up nor be overwritten before the user fixes it.
    private func readLocal() throws -> Local? {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
        let data = try Data(contentsOf: fileURL)
        let config = try JSONDecoder().decode(GlucoBarConfig.self, from: data)
        let modified = (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.modificationDate] as? Date) ?? Date()
        return Local(data: data, config: config, modified: modified)
    }

    private func writeLocal(_ data: Data) throws {
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: fileURL, options: .atomic)
    }
}
