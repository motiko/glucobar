import Foundation

/// What the GlucoBar Live Activity shows (its ActivityKit content state). The Relay sends it in
/// Live Activity pushes and the iPhone app decodes it with ActivityKit's default JSONDecoder,
/// so it holds no Dates: times are seconds since 1970.
public struct LiveGlance: Codable, Hashable, Sendable {
    public var mgPerDL: Double
    public var readingTime: Double
    public var trend: Trend?
    public var deltaMgPerDL: Double?
    public var unit: GlucoseUnit
    public var range: GlucoseRange
    public var staleAfterMinutes: Int
    /// Firing Alerts that aren't Snoozed.
    public var alerting: [AlertKind]
    /// The latest Snooze end, while any Alert is Snoozed.
    public var snoozedUntil: Double?

    public init(mgPerDL: Double, readingTime: Double, trend: Trend? = nil, deltaMgPerDL: Double? = nil,
                unit: GlucoseUnit = .mgPerDL, range: GlucoseRange = .inRange, staleAfterMinutes: Int = 15,
                alerting: [AlertKind] = [], snoozedUntil: Double? = nil) {
        self.mgPerDL = mgPerDL
        self.readingTime = readingTime
        self.trend = trend
        self.deltaMgPerDL = deltaMgPerDL
        self.unit = unit
        self.range = range
        self.staleAfterMinutes = staleAfterMinutes
        self.alerting = alerting
        self.snoozedUntil = snoozedUntil
    }

    /// nil without a Reading.
    public init?(_ state: RelayState) {
        guard let r = state.latest else { return nil }
        self.init(mgPerDL: r.glucose.mgPerDL, readingTime: r.timestamp.timeIntervalSince1970, trend: r.trend,
                  deltaMgPerDL: state.delta?.mgPerDL, unit: state.unit, range: state.range(of: r.glucose),
                  staleAfterMinutes: state.staleAfterMinutes,
                  alerting: state.firing.filter { state.snoozedUntil[$0] == nil },
                  snoozedUntil: state.snoozedUntil.values.max()?.timeIntervalSince1970)
    }

    public var glucose: Glucose { Glucose(mgPerDL: mgPerDL) }
    public var readingDate: Date { Date(timeIntervalSince1970: readingTime) }
    public var staleDate: Date { readingDate.addingTimeInterval(TimeInterval(staleAfterMinutes * 60)) }
    public var delta: Glucose? { deltaMgPerDL.map(Glucose.init(mgPerDL:)) }
}

/// Live Activity pushes from the Relay (apns-push-type: liveactivity).
public enum LiveActivityPush {
    /// Live Activity pushes go to the iPhone app's bundle id plus this.
    public static let topicSuffix = ".push-type.liveactivity"
    /// Must match the ActivityAttributes type name in the iPhone app.
    public static let attributesType = "GlucoseActivityAttributes"
    /// iOS ends a Live Activity after 8 hours; the Relay starts a fresh one before that.
    public static let maxAge: TimeInterval = 7.5 * 3600
    /// Fewest seconds between two high-priority updates; others go at low priority, which iOS
    /// delivers opportunistically. Changes in what it shows at a glance always go high.
    public static let highPriorityInterval: TimeInterval = 5 * 60

    public enum Event: String, Sendable { case start, update, end }

    public static func payload(_ event: Event, glance: LiveGlance, now: Date = Date()) throws -> Data {
        let content = try JSONSerialization.jsonObject(with: JSONEncoder().encode(glance))
        var aps: [String: Any] = [
            "timestamp": Int(now.timeIntervalSince1970),
            "event": event.rawValue,
            "content-state": content,
        ]
        switch event {
        case .start:
            aps["attributes-type"] = attributesType
            aps["attributes"] = [String: Any]()
            aps["stale-date"] = Int(glance.staleDate.timeIntervalSince1970)
            // iOS requires an alert to start a Live Activity by push; no sound.
            aps["alert"] = ["title": "GlucoBar", "body": "Live glucose is on"]
        case .update:
            aps["stale-date"] = Int(glance.staleDate.timeIntervalSince1970)
        case .end:
            aps["dismissal-date"] = Int(now.timeIntervalSince1970)
        }
        return try JSONSerialization.data(withJSONObject: ["aps": aps])
    }
}
