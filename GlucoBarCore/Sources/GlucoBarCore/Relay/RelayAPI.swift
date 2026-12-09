import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The Relay's HTTP API (ADR 0004), shared by the Relay and every Device.
///
/// Every route except `GET /health` needs `Authorization: Bearer <relay.token>`.
///   GET  /state     → RelayState
///   POST /snooze    SnoozeRequest → RelayState
///   POST /devices   DeviceRegistration → 204
///   POST /devices/remove  DeviceRemoval → 204
///   POST /test-push sends a test Push Action to every Device → 204
public enum RelayAPI {
    public static let defaultPort = 8787

    public static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.sortedKeys]
        return e
    }()

    public static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()
}

/// What a Device shows: the Relay's view of the Patient's glucose and Alerts.
public struct RelayState: Codable, Sendable, Equatable {
    /// Readings of the last `RelayState.historyHours`, oldest first.
    public var readings: [Reading]
    public var delta: Glucose?
    public var unit: GlucoseUnit
    public var thresholds: Thresholds
    public var staleAfterMinutes: Int
    /// Alerts in an episode that has fired.
    public var firing: [AlertKind]
    /// Snooze end per Alert, only while Snoozed.
    public var snoozedUntil: [AlertKind: Date]
    /// nil when the last poll worked; otherwise why it didn't.
    public var sourceError: String?
    public var lastPoll: Date?

    public static let historyHours = 24

    public init(readings: [Reading] = [], delta: Glucose? = nil, unit: GlucoseUnit = .mgPerDL,
                thresholds: Thresholds = Thresholds(), staleAfterMinutes: Int = 15,
                firing: [AlertKind] = [], snoozedUntil: [AlertKind: Date] = [:],
                sourceError: String? = nil, lastPoll: Date? = nil) {
        self.readings = readings
        self.delta = delta
        self.unit = unit
        self.thresholds = thresholds
        self.staleAfterMinutes = staleAfterMinutes
        self.firing = firing
        self.snoozedUntil = snoozedUntil
        self.sourceError = sourceError
        self.lastPoll = lastPoll
    }

    public var latest: Reading? { readings.last }

    public func isStale(now: Date = Date()) -> Bool {
        latest?.isStale(now: now, threshold: TimeInterval(staleAfterMinutes * 60)) ?? true
    }

    /// Adds new Readings and drops the ones older than the history window.
    public mutating func merge(_ new: [Reading], now: Date) {
        let cutoff = now.addingTimeInterval(-TimeInterval(Self.historyHours * 3600))
        var byTime = Dictionary(readings.map { ($0.timestamp, $0) }, uniquingKeysWith: { a, _ in a })
        for r in new { byTime[r.timestamp] = r }
        readings = byTime.values.filter { $0.timestamp >= cutoff }.sorted { $0.timestamp < $1.timestamp }
    }
}

public struct SnoozeRequest: Codable, Sendable, Equatable {
    public var minutes: Int
    public init(minutes: Int) { self.minutes = minutes }
}

/// A Device asking for Push Actions. Re-sent whenever iOS hands the app a token.
public struct DeviceRegistration: Codable, Sendable, Equatable, Hashable {
    public enum Environment: String, Codable, Sendable { case sandbox, production }
    /// The iPhone gets Alert notifications; the Watch gets the Relay's state as background
    /// pushes (Alert notifications reach it mirrored from the iPhone). The Live Activity kinds
    /// are ActivityKit tokens of the iPhone app: one to start a Live Activity, one to update
    /// the running one.
    public enum Kind: String, Codable, Sendable { case phone, watch, liveActivityStart, liveActivity }
    /// The APNs device token, hex.
    public var token: String
    public var environment: Environment
    public var name: String?
    public var kind: Kind

    public init(token: String, environment: Environment, name: String? = nil, kind: Kind = .phone) {
        self.token = token
        self.environment = environment
        self.name = name
        self.kind = kind
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        token = try c.decode(String.self, forKey: .token)
        environment = try c.decode(Environment.self, forKey: .environment)
        name = try c.decodeIfPresent(String.self, forKey: .name)
        kind = try c.decodeIfPresent(Kind.self, forKey: .kind) ?? .phone // registrations before the Watch app
    }

    /// The APNs topic for this Device, given the iPhone app's topic.
    public func apnsTopic(phoneTopic: String) -> String {
        switch kind {
        case .phone: phoneTopic
        case .watch: phoneTopic + WatchPush.topicSuffix
        case .liveActivityStart, .liveActivity: phoneTopic + LiveActivityPush.topicSuffix
        }
    }
}

/// Asks the Relay to forget a token (e.g. the Live Activity was turned off).
public struct DeviceRemoval: Codable, Sendable, Equatable {
    public var token: String
    public init(token: String) { self.token = token }
}

/// The Relay's state sent to the Watch app as a background push.
public enum WatchPush {
    /// The Watch app's bundle id is the iPhone app's plus this.
    public static let topicSuffix = ".watchkitapp"
    /// The payload key holding the compacted RelayState.
    public static let stateKey = "state"
    /// Hours of Readings a push carries (one every `spacing`), to stay under APNs' 4 KB limit.
    public static let historyHours = 2
    public static let spacing: TimeInterval = 5 * 60
    /// Fewest seconds between two pushes for a new Reading; changes in Alerts, Snooze or range go out at once.
    public static let minInterval: TimeInterval = 5 * 60

    /// The whole push payload: `{"aps":{"content-available":1},"state":{...}}`.
    public static func payload(_ state: RelayState, now: Date = Date()) throws -> Data {
        let stateJSON = try RelayAPI.encoder.encode(state.compacted(now: now))
        return Data("{\"aps\":{\"content-available\":1},\"\(stateKey)\":".utf8) + stateJSON + Data("}".utf8)
    }

    /// Reads the state back out of a push's userInfo.
    public static func state(from userInfo: [AnyHashable: Any]) -> RelayState? {
        guard let object = userInfo[stateKey],
              let data = try? JSONSerialization.data(withJSONObject: object) else { return nil }
        return try? RelayAPI.decoder.decode(RelayState.self, from: data)
    }

    /// What a Watch shows at a glance; a change here is pushed without waiting for `minInterval`.
    public static func glanceKey(_ state: RelayState, now: Date) -> String {
        let range = state.latest.map { state.range(of: $0.glucose).rawValue } ?? "none"
        let snoozed = state.snoozedUntil.keys.map(\.rawValue).sorted()
        return [range, state.isStale(now: now) ? "stale" : "fresh",
                state.firing.map(\.rawValue).joined(separator: ","), snoozed.joined(separator: ",")]
            .joined(separator: "|")
    }
}

/// Where a Reading sits against the Patient's thresholds.
public enum GlucoseRange: String, Codable, Sendable {
    case urgentLow, low, inRange, high

    public var displayName: String {
        switch self {
        case .urgentLow: "Urgent Low"
        case .low: "Low"
        case .inRange: "In range"
        case .high: "High"
        }
    }
}

extension RelayState {
    public func range(of g: Glucose) -> GlucoseRange {
        if g < thresholds.urgentLow { return .urgentLow }
        if g < thresholds.low { return .low }
        if g > thresholds.high { return .high }
        return .inRange
    }

    /// The state with only the last `WatchPush.historyHours` of Readings, one per
    /// `WatchPush.spacing` plus the latest, so it fits a push payload.
    public func compacted(now: Date = Date()) -> RelayState {
        var copy = self
        let cutoff = now.addingTimeInterval(-TimeInterval(WatchPush.historyHours * 3600))
        var kept: [Reading] = []
        for r in readings.reversed() where r.timestamp >= cutoff {
            if let last = kept.last, last.timestamp.timeIntervalSince(r.timestamp) < WatchPush.spacing - 30 { continue }
            kept.append(r)
        }
        if kept.isEmpty, let latest = readings.last { kept = [latest] } // Stale, but still the latest
        copy.readings = kept.reversed()
        copy.sourceError = sourceError.map { String($0.prefix(120)) }
        return copy
    }
}

/// Talks to the Relay from a Device.
public struct RelayClient: Sendable {
    public var baseURL: URL
    public var token: String
    public var session: URLSession

    public init(baseURL: URL, token: String, session: URLSession = .shared) {
        self.baseURL = baseURL
        self.token = token
        self.session = session
    }

    public func state() async throws -> RelayState {
        try await send("GET", "state", body: Optional<SnoozeRequest>.none)
    }

    public func snooze(minutes: Int) async throws -> RelayState {
        try await send("POST", "snooze", body: SnoozeRequest(minutes: minutes))
    }

    public func register(_ device: DeviceRegistration) async throws {
        let _: Empty = try await send("POST", "devices", body: device)
    }

    public func remove(token: String) async throws {
        let _: Empty = try await send("POST", "devices/remove", body: DeviceRemoval(token: token))
    }

    private struct Empty: Decodable {}

    private func send<Body: Encodable, Out: Decodable>(_ method: String, _ path: String, body: Body?) async throws -> Out {
        var request = URLRequest(url: baseURL.appendingPathComponent(path), timeoutInterval: 15)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body {
            request.httpBody = try RelayAPI.encoder.encode(body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw ActionError.httpStatus(status, String(decoding: data, as: UTF8.self))
        }
        if Out.self == Empty.self { return Empty() as! Out }
        return try RelayAPI.decoder.decode(Out.self, from: data)
    }
}
