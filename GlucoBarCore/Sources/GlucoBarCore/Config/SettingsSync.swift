import Foundation

/// Syncs settings by keeping config.json in GlucoBar's iCloud container and pointing the usual
/// path (~/.config/glucobar/config.json) at it with a symlink. The container is shared with the
/// iPhone app and the Relay (ADR 0004). Secrets stay in the (iCloud) Keychain.
///
/// Builds before the container existed synced through a plain iCloud Drive folder
/// (`iCloud Drive/GlucoBar/config.json`); `migrateFromLegacy()` moves such a Mac over.
public struct SettingsSync: Sendable {
    /// The path GlucoBar (and the user's hand edits) use; becomes a symlink while syncing.
    public let localURL: URL
    /// The iCloud container's root, or a temp dir in tests.
    public let cloudRoot: URL
    /// The iCloud Drive root the legacy sync used, or a temp dir in tests.
    public let legacyRoot: URL
    private var fileManager: FileManager { .default }

    public init(localURL: URL, cloudRoot: URL = SettingsSync.container, legacyRoot: URL = SettingsSync.iCloudDrive) {
        self.localURL = localURL
        self.cloudRoot = cloudRoot
        self.legacyRoot = legacyRoot
    }

    public static let containerIdentifier = "iCloud.dev.moti.glucobar"

    private static var mobileDocuments: URL {
        URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent("Library/Mobile Documents", isDirectory: true)
    }

    /// GlucoBar's iCloud container as macOS lays it out on disk. It exists once a build signed
    /// with the container entitlement has run on this Mac (or another Mac's build synced it here).
    public static var container: URL {
        mobileDocuments.appendingPathComponent("iCloud~dev~moti~glucobar", isDirectory: true)
    }

    /// The user's iCloud Drive folder, where the legacy sync kept config.json.
    public static var iCloudDrive: URL {
        mobileDocuments.appendingPathComponent("com~apple~CloudDocs", isDirectory: true)
    }

    public var cloudURL: URL {
        cloudRoot.appendingPathComponent("Documents/config.json")
    }

    /// Where builds before the iCloud container kept the synced file.
    public var legacyURL: URL {
        legacyRoot.appendingPathComponent("GlucoBar/config.json")
    }

    /// iCloud Drive is on and GlucoBar's container is set up on this Mac.
    public var isAvailable: Bool { fileManager.fileExists(atPath: cloudRoot.path) }

    public var isEnabled: Bool { symlinkPoints(to: cloudURL) }

    /// This Mac still syncs through the legacy iCloud Drive folder.
    public var isLegacyEnabled: Bool { symlinkPoints(to: legacyURL) }

    private func symlinkPoints(to url: URL) -> Bool {
        guard let dest = try? fileManager.destinationOfSymbolicLink(atPath: localURL.path) else { return false }
        return URL(fileURLWithPath: dest).standardizedFileURL.path == url.standardizedFileURL.path
    }

    /// Another Mac already syncs settings (the file may still be downloading).
    public var cloudCopyExists: Bool {
        fileManager.fileExists(atPath: cloudURL.path) || fileManager.fileExists(atPath: placeholderURL.path)
    }

    /// iCloud's stand-in for a file it hasn't downloaded: ".config.json.icloud".
    private var placeholderURL: URL { Self.placeholder(for: cloudURL) }

    private static func placeholder(for url: URL) -> URL {
        url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).icloud")
    }

    /// Moves a Mac that syncs through the legacy iCloud Drive folder to the container. Returns
    /// whether it did. The container's copy wins if another device already put one there;
    /// otherwise the legacy file is copied in. The legacy file stays (with a note beside it) so
    /// Macs still on an older GlucoBar keep their settings instead of starting from defaults.
    @discardableResult
    public func migrateFromLegacy() throws -> Bool {
        guard isLegacyEnabled, isAvailable else { return false }
        if !cloudCopyExists {
            ensureDownloaded(legacyURL)
            guard fileManager.fileExists(atPath: legacyURL.path) else { return false }
            try fileManager.createDirectory(at: cloudURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fileManager.copyItem(at: legacyURL, to: cloudURL)
            let note = legacyURL.deletingLastPathComponent().appendingPathComponent("README.txt")
            try? Data(Self.legacyNote.utf8).write(to: note, options: .atomic)
        }
        try fileManager.removeItem(at: localURL)
        try fileManager.createSymbolicLink(at: localURL, withDestinationURL: cloudURL)
        return true
    }

    static let legacyNote = """
        GlucoBar no longer reads config.json from this folder. Its settings now live in the \
        GlucoBar folder of iCloud Drive (the app's own iCloud container), which the iPhone app \
        can reach too. This copy is kept for Macs that still run an older GlucoBar; update \
        those and you can delete this folder.

        """

    /// Starts syncing. `useCloudCopy`: take the settings already in iCloud (this Mac's file is kept
    /// as config.before-sync.json); otherwise this Mac's settings replace the iCloud copy.
    public func enable(useCloudCopy: Bool) throws {
        try fileManager.createDirectory(at: cloudURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fileManager.createDirectory(at: localURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let hasLocal = fileManager.fileExists(atPath: localURL.path)
        if useCloudCopy && cloudCopyExists {
            if hasLocal {
                let backup = localURL.deletingLastPathComponent().appendingPathComponent("config.before-sync.json")
                try? fileManager.removeItem(at: backup)
                try fileManager.moveItem(at: localURL, to: backup)
            }
            ensureDownloaded()
        } else if hasLocal {
            try? fileManager.removeItem(at: cloudURL)
            try fileManager.moveItem(at: localURL, to: cloudURL)
        }
        try fileManager.createSymbolicLink(at: localURL, withDestinationURL: cloudURL)
    }

    /// Stops syncing: this Mac keeps a plain copy of the current settings; iCloud's copy stays for other Macs.
    public func disable() throws {
        guard isEnabled else { return }
        ensureDownloaded()
        let data = try? Data(contentsOf: cloudURL)
        try fileManager.removeItem(at: localURL)
        if let data { try data.write(to: localURL, options: .atomic) }
    }

    /// If iCloud has evicted the file to save space, fetch it, waiting up to `timeout` seconds so
    /// GlucoBar doesn't start from defaults (and then overwrite the synced settings with them).
    public func ensureDownloaded(timeout: TimeInterval = 10) {
        ensureDownloaded(cloudURL, timeout: timeout)
    }

    private func ensureDownloaded(_ url: URL, timeout: TimeInterval = 10) {
        guard !fileManager.fileExists(atPath: url.path),
              fileManager.fileExists(atPath: Self.placeholder(for: url).path) else { return }
        #if canImport(Darwin)
        try? fileManager.startDownloadingUbiquitousItem(at: url)
        #endif
        let deadline = Date().addingTimeInterval(timeout)
        while !fileManager.fileExists(atPath: url.path), Date() < deadline {
            Thread.sleep(forTimeInterval: 0.2)
        }
    }
}
