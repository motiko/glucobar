import GlucoBarCore
import SwiftUI

/// Edits the shared config (synced through CloudKit): the same thresholds and Alerts every Mac
/// and the Relay use. Actions are set up on a Mac.
struct PhoneSettingsView: View {
    let model: PhoneModel
    @State var draft: GlucoBarConfig
    @Environment(\.dismiss) private var dismiss

    private var unit: GlucoseUnit { model.unit }

    var body: some View {
        NavigationStack {
            Form {
                Section("Thresholds") {
                    thresholdRow("Urgent Low", \.urgentLow)
                    thresholdRow("Low", \.low)
                    thresholdRow("High", \.high)
                }
                ForEach(AlertKind.allCases, id: \.self) { kind in
                    alertSection(kind)
                }
                Section {
                    Stepper("Stale after \(draft.display.staleAfterMinutes) min",
                            value: $draft.display.staleAfterMinutes, in: 5...60, step: 5)
                } footer: {
                    Text("A Reading older than this is Stale and raises Signal Loss.")
                }
                if let relay = draft.relay {
                    Section("Relay") {
                        LabeledContent("Address", value: relay.url)
                    }
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        model.save(draft)
                        dismiss()
                    }
                    .disabled(!isValid)
                }
            }
        }
    }

    private var isValid: Bool {
        let t = draft.thresholds
        return t.urgentLow < t.low && t.low < t.high
    }

    private var step: Double { unit == .mmolPerL ? 0.1 : 1 }

    private func thresholdRow(_ title: String, _ key: WritableKeyPath<Thresholds, Glucose>) -> some View {
        let binding = Binding<Double>(
            get: { draft.thresholds[keyPath: key].value(in: unit) },
            set: { v in
                draft.thresholds[keyPath: key] = unit == .mmolPerL ? Glucose(mmolPerL: v) : Glucose(mgPerDL: v)
            })
        return Stepper(value: binding, in: (unit == .mmolPerL ? 2...25 : 40...400), step: step) {
            LabeledContent(title, value: "\(draft.thresholds[keyPath: key].formatted(in: unit)) \(unit.rawValue)")
        }
    }

    @ViewBuilder private func alertSection(_ kind: AlertKind) -> some View {
        let settings = Binding<AlertSettings>(
            get: { draft.alerts[kind] ?? AlertSettings.defaults[kind]! },
            set: { draft.alerts[kind] = $0 })
        Section {
            Toggle("On", isOn: settings.enabled)
            if settings.wrappedValue.enabled {
                Stepper("Repeat every \(settings.wrappedValue.repeatMinutes) min",
                        value: settings.repeatMinutes, in: 5...240, step: 5)
                if kind == .low || kind == .high {
                    Toggle(kind == .low ? "Only while falling fast" : "Only while rising fast",
                           isOn: settings.onlyWithFastTrend)
                }
                LabeledContent("Actions", value: actionNames(settings.wrappedValue.actions))
                    .font(.caption)
            }
        } header: {
            Text(kind.displayName)
        }
    }

    private func actionNames(_ names: [String]) -> String {
        names.isEmpty ? "none" : names.map { name in
            switch draft.actions[name] {
            case .push: "iPhone"
            case .ntfy: "ntfy"
            case .sound(let s): s.sound == .urgent ? "Mac urgent sound" : "Mac sound"
            case .webhook: "webhook"
            case .telegram: "Telegram"
            case nil: name
            }
        }.joined(separator: ", ")
    }
}
