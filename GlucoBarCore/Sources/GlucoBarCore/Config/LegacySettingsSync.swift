import Foundation

/// The settings sync builds before CloudKit used (docs/adr/0006): config.json lived in GlucoBar's
/// iCloud container (or, earlier still, in `iCloud Drive/GlucoBar`) and the usual path was a
/// symlink to it. That needed iCloud Drive, and when iCloud Drive went off the file vanished and
/// GlucoBar started signed out. This turns such a Mac back into one with a plain local file.
public struct LegacySettingsSync: Sendable {
    /// The path GlucoBar uses (~/.config/glucobar/config.json).
    public let localURL: URL
    /// GlucoBar's iCloud container root, or a temp dir in tests.
    public let cloudRoot: URL
    /// The iCloud Drive root the oldest sync used, or a temp dir in tests.
    public let legacyRoot: URL
    private var fileManager: FileManager { .default }

    public init(localURL: URL, cloudRoot: URL = LegacySettingsSync.container, legacyRoot: URL = LegacySettingsSync.iCloudDrive) {
        self.localURL = localURL
        self.cloudRoot = cloudRoot
        self.legacyRoot = legacyRoot
    }

    public static let containerIdentifier = "iCloud.dev.moti.glucobar"

    private static var mobileDocuments: URL {
        URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent("Library/Mobile Documents", isDirectory: true)
    }

    /// GlucoBar's iCloud container as macOS lays it out on disk.
    public static var container: URL {
        mobileDocuments.appendingPathComponent("iCloud~dev~moti~glucobar", isDirectory: true)
    }

    public static var iCloudDrive: URL {
        mobileDocuments.appendingPathComponent("com~apple~CloudDocs", isDirectory: true)
    }

    /// config.json in the container: what the Relay and iPhone read before CloudKit.
    public var cloudURL: URL { cloudRoot.appendingPathComponent("Documents/config.json") }

    /// config.json in iCloud Drive/GlucoBar: what the oldest builds synced.
    public var legacyURL: URL { legacyRoot.appendingPathComponent("GlucoBar/config.json") }

    /// The usual path is a symlink into either old sync location.
    public var isLinked: Bool {
        guard let dest = try? fileManager.destinationOfSymbolicLink(atPath: localURL.path) else { return false }
        let path = URL(fileURLWithPath: dest).standardizedFileURL.path
        return path == cloudURL.standardizedFileURL.path || path == legacyURL.standardizedFileURL.path
    }

    /// Replaces the symlink with a plain copy of the file it points to. Returns whether this Mac
    /// synced the old way, i.e. should keep syncing (now through CloudKit). If iCloud Drive is off,
    /// the target is gone and the symlink is just removed: the settings come back from CloudKit.
    @discardableResult
    public func unlink() throws -> Bool {
        guard isLinked, let dest = try? fileManager.destinationOfSymbolicLink(atPath: localURL.path) else { return false }
        let target = URL(fileURLWithPath: dest, relativeTo: localURL.deletingLastPathComponent())
        ensureDownloaded(target)
        let data = try? Data(contentsOf: target)
        try fileManager.removeItem(at: localURL)
        if let data { try data.write(to: localURL, options: .atomic) }
        return true
    }

    /// The container's config.json if it is there (for seeding CloudKit from a device that still
    /// has it), waiting briefly if iCloud evicted it.
    public func containerCopy() -> Data? {
        ensureDownloaded(cloudURL)
        return try? Data(contentsOf: cloudURL)
    }

    private func ensureDownloaded(_ url: URL, timeout: TimeInterval = 10) {
        let placeholder = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).icloud")
        guard !fileManager.fileExists(atPath: url.path), fileManager.fileExists(atPath: placeholder.path) else { return }
        #if canImport(Darwin)
        try? fileManager.startDownloadingUbiquitousItem(at: url)
        #endif
        let deadline = Date().addingTimeInterval(timeout)
        while !fileManager.fileExists(atPath: url.path), Date() < deadline {
            Thread.sleep(forTimeInterval: 0.2)
        }
    }
}
