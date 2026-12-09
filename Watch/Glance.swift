import GlucoBarCore
import SwiftUI

/// What the Watch app and complications show for a state at a moment. Range reads by text as
/// well as colour (PRODUCT.md accessibility).
struct Glance {
    let state: RelayState
    let now: Date

    var reading: Reading? { state.latest }
    var unit: GlucoseUnit { state.unit }
    var stale: Bool { state.isStale(now: now) }
    var range: GlucoseRange? { reading.map { state.range(of: $0.glucose) } }

    var value: String { reading?.glucose.formatted(in: unit) ?? "--" }
    var arrow: String { stale ? "" : reading?.trend?.arrow ?? "" }
    var delta: String? { state.delta.map { Delta.formatted($0, in: unit) } }

    /// "Stale", "Low", "In range"…
    var label: String { stale ? "Stale" : range?.displayName ?? "No Reading" }
    /// Short label for tight complications; nil when in range.
    var shortLabel: String? {
        if stale { return "OLD" }
        switch range {
        case .urgentLow: return "URG"
        case .low: return "LOW"
        case .high: return "HIGH"
        case .inRange, nil: return nil
        }
    }

    var age: String {
        guard let reading else { return "" }
        let minutes = max(0, Int(now.timeIntervalSince(reading.timestamp) / 60))
        return minutes == 0 ? "now" : "\(minutes) min ago"
    }

    /// "now", "4m", "2h": for tight complications.
    var shortAge: String {
        guard let reading else { return "" }
        let minutes = max(0, Int(now.timeIntervalSince(reading.timestamp) / 60))
        if minutes == 0 { return "now" }
        return minutes < 60 ? "\(minutes)m" : "\(minutes / 60)h"
    }

    var color: Color {
        if stale { return .secondary }
        switch range {
        case .urgentLow: return .red
        case .low, .high: return .orange
        case .inRange, nil: return .primary
        }
    }

    static func color(for g: Glucose, in state: RelayState) -> Color {
        switch state.range(of: g) {
        case .urgentLow: .red
        case .low, .high: .orange
        case .inRange: .green
        }
    }
}
