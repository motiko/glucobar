import ActivityKit
import GlucoBarCore
import SwiftUI
import WidgetKit

@main
struct GlucoBarPhoneWidgets: WidgetBundle {
    var body: some Widget { GlucoseLiveActivity() }
}

/// The Live Activity the Relay keeps current by push: lock screen, Dynamic Island, and the
/// Watch's Smart Stack. Range reads by text as well as colour (PRODUCT.md accessibility).
struct GlucoseLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: GlucoseActivityAttributes.self) { context in
            LiveActivityView(glance: context.state, stale: context.isStale)
                .activityBackgroundTint(nil)
        } dynamicIsland: { context in
            let g = context.state
            let stale = context.isStale
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    ValueText(glance: g, stale: stale, size: 36)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    VStack(alignment: .trailing) {
                        Text(label(g, stale: stale)).font(.headline).foregroundStyle(color(g, stale: stale))
                        AgeText(glance: g)
                    }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    if let d = g.delta { Text("Δ \(Delta.formatted(d, in: g.unit)) \(g.unit.rawValue)").font(.caption) }
                }
            } compactLeading: {
                ValueText(glance: g, stale: stale, size: 16, showsArrow: false)
            } compactTrailing: {
                Text(shortLabel(g, stale: stale) ?? "").font(.caption2.bold()).foregroundStyle(color(g, stale: stale))
            } minimal: {
                Text(g.glucose.formatted(in: g.unit)).font(.caption2.bold()).foregroundStyle(color(g, stale: stale))
            }
        }
        .supplementalActivityFamilies([.small])
    }
}

struct LiveActivityView: View {
    let glance: LiveGlance
    let stale: Bool
    @Environment(\.activityFamily) private var family

    var body: some View {
        switch family {
        case .small: watch
        default: lockScreen
        }
    }

    /// Lock screen and StandBy.
    private var lockScreen: some View {
        HStack(alignment: .center) {
            ValueText(glance: glance, stale: stale, size: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text(label(glance, stale: stale)).font(.headline).foregroundStyle(color(glance, stale: stale))
                HStack(spacing: 6) {
                    if let d = glance.delta { Text("Δ \(Delta.formatted(d, in: glance.unit))") }
                    AgeText(glance: glance)
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
            }
            Spacer()
            if !glance.alerting.isEmpty {
                Image(systemName: glance.alerting.contains(.urgentLow) ? "exclamationmark.triangle.fill" : "bell.fill")
                    .foregroundStyle(glance.alerting.contains(.urgentLow) ? .red : .orange)
                    .accessibilityLabel(glance.alerting.map(\.displayName).joined(separator: ", "))
            } else if let until = glance.snoozedUntil {
                Label("until \(Date(timeIntervalSince1970: until).formatted(date: .omitted, time: .shortened))",
                      systemImage: "bell.slash").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding()
    }

    /// The Watch's Smart Stack.
    private var watch: some View {
        HStack {
            ValueText(glance: glance, stale: stale, size: 30)
            VStack(alignment: .leading) {
                Text(label(glance, stale: stale)).font(.caption.bold()).foregroundStyle(color(glance, stale: stale))
                AgeText(glance: glance).font(.caption2)
            }
        }
        .padding(8)
    }
}

/// "124 ↗", struck through when Stale.
struct ValueText: View {
    let glance: LiveGlance
    let stale: Bool
    let size: CGFloat
    var showsArrow = true

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 2) {
            Text(glance.glucose.formatted(in: glance.unit))
                .font(.system(size: size, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .strikethrough(stale)
                .foregroundStyle(color(glance, stale: stale))
            if showsArrow, !stale, let arrow = glance.trend?.arrow { Text(arrow).font(.system(size: size * 0.6)) }
        }
    }
}

/// How old the Reading is, kept current by the system between pushes.
struct AgeText: View {
    let glance: LiveGlance
    var body: some View {
        Text(glance.readingDate, style: .relative).monospacedDigit().foregroundStyle(.secondary)
    }
}

private func label(_ g: LiveGlance, stale: Bool) -> String { stale ? "Stale" : g.range.displayName }

private func shortLabel(_ g: LiveGlance, stale: Bool) -> String? {
    if stale { return "OLD" }
    switch g.range {
    case .urgentLow: return "URG"
    case .low: return "LOW"
    case .high: return "HIGH"
    case .inRange: return g.trend?.arrow
    }
}

private func color(_ g: LiveGlance, stale: Bool) -> Color {
    if stale { return .secondary }
    switch g.range {
    case .urgentLow: return .red
    case .low, .high: return .orange
    case .inRange: return .primary
    }
}
