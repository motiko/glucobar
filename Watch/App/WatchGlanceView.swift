import Charts
import GlucoBarCore
import SwiftUI

/// The Watch app: the current Reading first (the number is the product), then Alerts with
/// Snooze and a short chart.
struct WatchGlanceView: View {
    let model: WatchModel

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if let state = model.state {
                        let glance = Glance(state: state, now: context.date)
                        reading(glance)
                        if !state.firing.isEmpty { alerts(state) }
                        if state.readings.count > 1 { chart(state) }
                    } else {
                        Text("No Reading yet").font(.headline).foregroundStyle(.secondary)
                        Text("Open GlucoBar on the iPhone once so the Relay knows this Watch.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    if let error = model.error {
                        Label(error, systemImage: "exclamationmark.circle")
                            .font(.footnote).foregroundStyle(.orange)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .overlay(alignment: .topTrailing) { if model.isBusy { ProgressView().controlSize(.small) } }
    }

    private func reading(_ glance: Glance) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(glance.value)
                    .font(.system(size: 52, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(glance.color)
                    .strikethrough(glance.stale)
                Text(glance.arrow).font(.title2)
            }
            Text(glance.label).font(.headline).foregroundStyle(glance.color)
            HStack(spacing: 6) {
                if let delta = glance.delta { Text("Δ \(delta)") }
                Text(glance.age)
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    private func alerts(_ state: RelayState) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(state.firing, id: \.self) { kind in
                VStack(alignment: .leading) {
                    Label(kind.displayName, systemImage: kind == .urgentLow ? "exclamationmark.triangle.fill" : "bell.fill")
                        .foregroundStyle(kind == .urgentLow ? .red : .orange)
                    if let until = state.snoozedUntil[kind] {
                        Text("Snoozed until \(until.formatted(date: .omitted, time: .shortened))")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
            HStack {
                ForEach([15, 30, 60], id: \.self) { minutes in
                    Button("\(minutes)") { Task { await model.snooze(minutes: minutes) } }
                        .accessibilityLabel("Snooze \(minutes) minutes")
                }
            }
            .disabled(model.isBusy)
            Text("Snooze (min)").font(.caption2).foregroundStyle(.secondary)
        }
    }

    private func chart(_ state: RelayState) -> some View {
        let unit = state.unit
        return Chart {
            RectangleMark(yStart: .value("Low", state.thresholds.low.value(in: unit)),
                          yEnd: .value("High", state.thresholds.high.value(in: unit)))
                .foregroundStyle(.green.opacity(0.15))
            ForEach(state.readings, id: \.timestamp) { r in
                PointMark(x: .value("Time", r.timestamp), y: .value("Glucose", r.glucose.value(in: unit)))
                    .symbolSize(12)
                    .foregroundStyle(Glance.color(for: r.glucose, in: state))
            }
        }
        .chartXAxis(.hidden)
        .frame(height: 80)
        .accessibilityLabel("Glucose, last \(WatchPush.historyHours) hours")
    }
}
