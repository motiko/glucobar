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
    /// The APNs device token, hex.
    public var token: String
    public var environment: Environment
    public var name: String?

    public init(token: String, environment: Environment, name: String? = nil) {
        self.token = token
        self.environment = environment
        self.name = name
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
