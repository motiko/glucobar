import CryptoKit
import Foundation
import GlucoBarCore

/// Sends Push Actions through Apple's push service with token (.p8) authentication.
actor APNsClient {
    struct Credentials: Equatable {
        var keyId: String
        var teamId: String
        var topic: String
        var pem: String
    }

    enum Failure: Error, CustomStringConvertible {
        /// The device token is no longer valid; forget the Device.
        case unregistered(String)
        case rejected(Int, String)

        var description: String {
            switch self {
            case .unregistered(let reason): "device unregistered (\(reason))"
            case .rejected(let status, let body): "APNs HTTP \(status): \(body.prefix(200))"
            }
        }
    }

    private var credentials: Credentials?
    private var cachedJWT: (token: String, issued: Date)?
    private let session = URLSession(configuration: .ephemeral)

    func configure(_ new: Credentials?) {
        guard new != credentials else { return }
        credentials = new
        cachedJWT = nil
    }

    var isConfigured: Bool { credentials != nil }

    func send(_ payload: Data, to device: DeviceRegistration, pushType: String = "alert",
              priority: Int = 10, collapseId: String? = nil, expiration: Date? = nil) async throws {
        guard let credentials else { throw Failure.rejected(0, "APNs key not configured") }
        let host = device.environment == .production ? "api.push.apple.com" : "api.sandbox.push.apple.com"
        var request = URLRequest(url: URL(string: "https://\(host)/3/device/\(device.token)")!)
        request.httpMethod = "POST"
        request.httpBody = payload
        request.setValue("bearer \(try jwt(credentials))", forHTTPHeaderField: "authorization")
        request.setValue(device.apnsTopic(phoneTopic: credentials.topic), forHTTPHeaderField: "apns-topic")
        if let expiration { request.setValue(String(Int(expiration.timeIntervalSince1970)), forHTTPHeaderField: "apns-expiration") }
        request.setValue(pushType, forHTTPHeaderField: "apns-push-type")
        request.setValue(String(priority), forHTTPHeaderField: "apns-priority")
        if let collapseId { request.setValue(collapseId, forHTTPHeaderField: "apns-collapse-id") }
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 200 { return }
        let reason = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["reason"] as? String
            ?? String(decoding: data, as: UTF8.self)
        if status == 410 || reason == "BadDeviceToken" || reason == "Unregistered" {
            throw Failure.unregistered(reason)
        }
        throw Failure.rejected(status, reason)
    }

    /// Provider token: ES256 JWT, reused for 50 minutes (Apple rejects ones older than an hour).
    private func jwt(_ c: Credentials) throws -> String {
        if let cached = cachedJWT, Date().timeIntervalSince(cached.issued) < 50 * 60 { return cached.token }
        let key = try P256.Signing.PrivateKey(pemRepresentation: c.pem)
        let now = Date()
        let header = Self.base64url(try JSONSerialization.data(withJSONObject: ["alg": "ES256", "kid": c.keyId]))
        let claims = Self.base64url(try JSONSerialization.data(withJSONObject: ["iss": c.teamId, "iat": Int(now.timeIntervalSince1970)]))
        let signingInput = "\(header).\(claims)"
        let signature = try key.signature(for: Data(signingInput.utf8)).rawRepresentation
        let token = "\(signingInput).\(Self.base64url(signature))"
        cachedJWT = (token, now)
        return token
    }

    private static func base64url(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
