import GlucoBarCore
import SwiftUI
import WidgetKit

/// Watch face complications with the latest Reading. The Watch app reloads them whenever a push
/// or the iPhone brings new state; the timeline only ages that state (minutes ago, Stale).
@main
struct GlucoBarComplication: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "GlucoBarReading", provider: Provider()) { entry in
            ComplicationView(entry: entry)
                .containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("Glucose")
        .description("Your latest Reading and Trend.")
        .supportedFamilies([.accessoryCircular, .accessoryRectangular, .accessoryInline, .accessoryCorner])
    }
}

struct Entry: TimelineEntry {
    let date: Date
    let state: RelayState?
}

struct Provider: TimelineProvider {
    func placeholder(in context: Context) -> Entry {
        Entry(date: .now, state: RelayState(readings: [Reading(glucose: Glucose(mgPerDL: 112), timestamp: .now, trend: .flat)]))
    }

    func getSnapshot(in context: Context, completion: @escaping (Entry) -> Void) {
        completion(context.isPreview && StateStore.load() == nil ? placeholder(in: context) : Entry(date: .now, state: StateStore.load()))
    }

    /// An entry every minute for the first hour after the Reading, then every 10 minutes up to
    /// 6 hours, so the age and Stale show without new data. A push reloads the timeline.
    func getTimeline(in context: Context, completion: @escaping (Timeline<Entry>) -> Void) {
        let state = StateStore.load()
        let now = Date()
        var entries = [Entry(date: now, state: state)]
        if let reading = state?.latest {
            let staleAt = reading.timestamp.addingTimeInterval(TimeInterval(state!.staleAfterMinutes * 60) + 1)
            let minutes = Array(1...60) + Array(stride(from: 70, through: 360, by: 10))
            var dates = minutes.map { reading.timestamp.addingTimeInterval(TimeInterval($0 * 60)) }
            dates.append(staleAt)
            entries += dates.filter { $0 > now }.sorted().map { Entry(date: $0, state: state) }
        }
        completion(Timeline(entries: entries, policy: .never))
    }
}

struct ComplicationView: View {
    let entry: Entry
    @Environment(\.widgetFamily) private var family

    var body: some View {
        if let state = entry.state {
            let glance = Glance(state: state, now: entry.date)
            switch family {
            case .accessoryCircular: circular(glance)
            case .accessoryRectangular: rectangular(glance)
            case .accessoryCorner: corner(glance)
            default: Text([glance.value, glance.arrow, glance.shortLabel ?? "", glance.shortAge].filter { !$0.isEmpty }.joined(separator: " "))
            }
        } else {
            Text("--").widgetAccentable()
        }
    }

    private func circular(_ glance: Glance) -> some View {
        VStack(spacing: 0) {
            Text(glance.value)
                .font(.system(size: 20, weight: .semibold, design: .rounded))
                .minimumScaleFactor(0.6)
                .strikethrough(glance.stale)
                .foregroundStyle(glance.color)
            Text([glance.shortLabel ?? glance.arrow, glance.shortAge].filter { !$0.isEmpty }.joined(separator: " "))
                .font(.system(size: 11, weight: .semibold))
                .minimumScaleFactor(0.7)
        }
        .widgetAccentable()
    }

    private func rectangular(_ glance: Glance) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(glance.value)
                    .font(.system(size: 28, weight: .semibold, design: .rounded))
                    .strikethrough(glance.stale)
                    .foregroundStyle(glance.color)
                    .widgetAccentable()
                Text(glance.arrow).font(.title3)
                Text(glance.unit.rawValue).font(.caption2).foregroundStyle(.secondary)
            }
            Text([glance.label, glance.delta.map { "Δ \($0)" }, glance.age].compactMap { $0 }.joined(separator: " · "))
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func corner(_ glance: Glance) -> some View {
        Text(glance.value)
            .font(.system(size: 22, weight: .semibold, design: .rounded))
            .strikethrough(glance.stale)
            .foregroundStyle(glance.color)
            .widgetCurvesContent()
            .widgetLabel { Text("\(glance.shortLabel ?? glance.arrow) \(glance.shortAge)") }
    }
}
