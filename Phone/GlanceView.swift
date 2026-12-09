import Charts
import GlucoBarCore
import SwiftUI

/// The main screen: the current Reading first (the number is the product), then the chart,
/// Alerts with Snooze, and where the data comes from.
struct GlanceView: View {
    let model: PhoneModel
    @State private var showSettings = false
    @State private var chartHours = 12
    @State private var liveActivity = LiveActivityManager.shared.isEnabled

    var body: some View {
        NavigationStack {
            List {
                Section { readingHeader }
                if let state = model.state, !state.firing.isEmpty { alertsSection(state) }
                if let state = model.state, !state.readings.isEmpty { chartSection(state) }
                statusSection
            }
            .navigationTitle("GlucoBar")
            .refreshable { await model.refresh() }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showSettings = true } label: { Image(systemName: "gearshape") }
                        .accessibilityLabel("Settings")
                        .disabled(model.config == nil)
                }
            }
            .sheet(isPresented: $showSettings) {
                if let config = model.config {
                    PhoneSettingsView(model: model, draft: config)
                }
            }
        }
    }

    // MARK: Reading

    @ViewBuilder private var readingHeader: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            if let state = model.state, let r = state.latest {
                let stale = state.isStale(now: context.date)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text(r.glucose.formatted(in: model.unit))
                            .font(.system(size: 72, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(color(for: r.glucose, state: state, stale: stale))
                            .strikethrough(stale)
                        VStack(alignment: .leading) {
                            if let arrow = r.trend?.arrow { Text(arrow).font(.system(size: 36)) }
                            Text(model.unit.rawValue).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    HStack(spacing: 12) {
                        if let d = state.delta { Text("Δ \(Delta.formatted(d, in: model.unit))") }
                        Text(age(of: r, now: context.date))
                        Text(rangeLabel(r.glucose, state: state, stale: stale))
                    }
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                }
                .padding(.vertical, 6)
                .accessibilityElement(children: .combine)
            } else {
                HStack {
                    Text(model.isRefreshing ? "Loading…" : "No Reading yet").font(.title2).foregroundStyle(.secondary)
                    Spacer()
                    if model.isRefreshing { ProgressView() }
                }
                .padding(.vertical, 20)
            }
        }
    }

    /// Range by text as well as colour (PRODUCT.md accessibility).
    private func rangeLabel(_ g: Glucose, state: RelayState, stale: Bool) -> String {
        if stale { return "Stale" }
        if g < state.thresholds.urgentLow { return "Urgent Low" }
        if g < state.thresholds.low { return "Low" }
        if g > state.thresholds.high { return "High" }
        return "In range"
    }

    private func color(for g: Glucose, state: RelayState, stale: Bool) -> Color {
        if stale { return .secondary }
        if g < state.thresholds.urgentLow { return .red }
        if g < state.thresholds.low || g > state.thresholds.high { return .orange }
        return .primary
    }

    private func age(of r: Reading, now: Date) -> String {
        let minutes = max(0, Int(now.timeIntervalSince(r.timestamp) / 60))
        return minutes == 0 ? "now" : "\(minutes) min ago"
    }

    // MARK: Alerts

    private func alertsSection(_ state: RelayState) -> some View {
        Section("Alerts") {
            ForEach(state.firing, id: \.self) { kind in
                HStack {
                    Label(kind.displayName, systemImage: kind == .urgentLow ? "exclamationmark.triangle.fill" : "bell.fill")
                        .foregroundStyle(kind == .urgentLow ? .red : .orange)
                    Spacer()
                    if let until = state.snoozedUntil[kind] {
                        Text("Snoozed until \(until.formatted(date: .omitted, time: .shortened))")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            HStack {
                ForEach(AppDelegate.snoozeMinutes, id: \.self) { minutes in
                    Button("\(minutes) min") { Task { await model.snooze(minutes: minutes) } }
                        .buttonStyle(.bordered)
                }
            }
            .accessibilityLabel("Snooze")
        }
    }

    // MARK: Chart

    private func chartSection(_ state: RelayState) -> some View {
        let cutoff = Date().addingTimeInterval(-Double(chartHours) * 3600)
        let points = state.readings.filter { $0.timestamp >= cutoff }
        let unit = model.unit
        return Section {
            Chart {
                RectangleMark(yStart: .value("Low", state.thresholds.low.value(in: unit)),
                              yEnd: .value("High", state.thresholds.high.value(in: unit)))
                    .foregroundStyle(.green.opacity(0.12))
                ForEach(points, id: \.timestamp) { r in
                    PointMark(x: .value("Time", r.timestamp), y: .value("Glucose", r.glucose.value(in: unit)))
                        .symbolSize(14)
                        .foregroundStyle(color(for: r.glucose, state: state, stale: false))
                }
            }
            .chartYAxisLabel(unit.rawValue)
            .frame(height: 220)
            .accessibilityLabel("Glucose, last \(chartHours) hours")
        } header: {
            Picker("Hours", selection: $chartHours) {
                ForEach([3, 6, 12, 24], id: \.self) { Text("\($0)h").tag($0) }
            }
            .pickerStyle(.segmented)
        }
    }

    // MARK: Status

    private var statusSection: some View {
        Section {
            if let error = model.relayError {
                Label(error, systemImage: "wifi.exclamationmark").foregroundStyle(.orange)
            }
            if let error = model.configError {
                Label(error, systemImage: "icloud.slash").foregroundStyle(.orange)
            }
            if let sourceError = model.state?.sourceError {
                Label("Relay: \(sourceError)", systemImage: "exclamationmark.circle").foregroundStyle(.orange)
            }
            if let last = model.lastFetch {
                LabeledContent("Updated", value: last.formatted(date: .omitted, time: .shortened))
            }
            Toggle("Live Activity", isOn: Binding(get: { liveActivity }, set: {
                liveActivity = $0
                LiveActivityManager.shared.isEnabled = $0
            }))
        } footer: {
            Text("Live Activity: your Reading on the lock screen, in the Dynamic Island and in the Watch's Smart Stack, kept current by the Relay. Not a medical device. Readings come from LibreLinkUp through your Relay; keep your CGM app as your primary alarm.")
        }
    }
}
