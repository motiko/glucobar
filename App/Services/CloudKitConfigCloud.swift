import CloudKit
import Foundation
import GlucoBarCore
#if os(macOS)
import Security
#endif

/// The synced config.json as one CloudKit record (docs/adr/0006): record "config" of type
/// "Config" in zone "glucobar" of the private database in GlucoBar's container. The file goes in
/// `json` (end-to-end encrypted: it holds the Follower email), the time it was edited in `editedAt`.
/// CloudKit needs only an iCloud account, not iCloud Drive. The record type must be deployed to
/// the Production schema first (Config/CloudKit.ckdb).
actor CloudKitConfigCloud: ConfigCloud {
    static let containerIdentifier = LegacySettingsSync.containerIdentifier
    private static let zoneID = CKRecordZone.ID(zoneName: "glucobar", ownerName: CKCurrentUserDefaultName)
    private static let recordID = CKRecord.ID(recordName: "config", zoneID: zoneID)

    /// Created only after `isEntitled` passed (see there).
    private lazy var container = CKContainer(identifier: Self.containerIdentifier)
    private var database: CKDatabase { container.privateCloudDatabase }
    private var zoneReady = false
    /// The record behind the last fetch, so a save carries its change tag.
    private var lastRecord: CKRecord?

    struct Unavailable: Error, LocalizedError {
        let reason: String
        var errorDescription: String? { reason }
    }

    /// Whether this build carries the CloudKit entitlement. Builds without the provisioning profile
    /// (ad-hoc) don't, and touching CKContainer there would crash, so they don't sync.
    static let isEntitled: Bool = {
        #if os(macOS)
        guard let task = SecTaskCreateFromSelf(nil),
              let value = SecTaskCopyValueForEntitlement(task, "com.apple.developer.icloud-services" as CFString, nil)
        else { return false }
        if let services = value as? [String] { return services.contains("CloudKit") }
        return (value as? String) == "*"
        #else
        return true
        #endif
    }()

    func fetch() async throws -> CloudConfig? {
        try await ensureReady()
        let record: CKRecord
        do {
            record = try await database.record(for: Self.recordID)
        } catch let error as CKError where error.code == .unknownItem {
            lastRecord = nil
            return nil
        } catch let error as CKError where error.code == .zoneNotFound || error.code == .userDeletedZone {
            zoneReady = false
            lastRecord = nil
            return nil
        }
        lastRecord = record
        guard let json = record.encryptedValues["json"] as? String else { return nil }
        let editedAt = record["editedAt"] as? Date ?? record.modificationDate ?? .distantPast
        return CloudConfig(json: Data(json.utf8), editedAt: editedAt, tag: record.recordChangeTag)
    }

    func save(_ json: Data, editedAt: Date, replacing: CloudConfig?) async throws {
        try await ensureReady()
        let record: CKRecord
        if let replacing, let last = lastRecord, last.recordChangeTag == replacing.tag {
            record = last
        } else if replacing == nil {
            record = CKRecord(recordType: "Config", recordID: Self.recordID)
        } else {
            throw ConfigCloudConflict()
        }
        record.encryptedValues["json"] = String(decoding: json, as: UTF8.self)
        record["editedAt"] = editedAt
        do {
            let result = try await database.modifyRecords(saving: [record], deleting: [], savePolicy: .ifServerRecordUnchanged)
            if case .success(let saved)? = result.saveResults[Self.recordID] {
                lastRecord = saved
            } else if case .failure(let error)? = result.saveResults[Self.recordID] {
                throw error
            }
        } catch let error as CKError where error.code == .serverRecordChanged {
            throw ConfigCloudConflict()
        } catch let error as CKError where error.code == .partialFailure {
            if let inner = error.partialErrorsByItemID?[Self.recordID] as? CKError, inner.code == .serverRecordChanged {
                throw ConfigCloudConflict()
            }
            throw error
        }
    }

    private func ensureReady() async throws {
        guard Self.isEntitled else { throw Unavailable(reason: "This build isn't signed for iCloud.") }
        switch try await container.accountStatus() {
        case .available: break
        case .noAccount: throw Unavailable(reason: "Not signed in to iCloud.")
        case .restricted: throw Unavailable(reason: "iCloud is restricted on this device.")
        case .temporarilyUnavailable: throw Unavailable(reason: "iCloud is temporarily unavailable.")
        default: throw Unavailable(reason: "iCloud account status unknown.")
        }
        guard !zoneReady else { return }
        _ = try await database.modifyRecordZones(saving: [CKRecordZone(zoneID: Self.zoneID)], deleting: [])
        zoneReady = true
    }

    /// A short, user-facing description of a sync failure.
    static func describe(_ error: Error) -> String {
        if let error = error as? Unavailable { return error.reason }
        guard let ck = error as? CKError else { return error.localizedDescription }
        switch ck.code {
        case .networkUnavailable, .networkFailure: return "Offline."
        case .notAuthenticated: return "Not signed in to iCloud."
        case .quotaExceeded: return "iCloud storage is full."
        case .serverRejectedRequest, .invalidArguments:
            return "iCloud rejected the settings (is the CloudKit schema deployed?): \(ck.localizedDescription)"
        default: return ck.localizedDescription
        }
    }
}
