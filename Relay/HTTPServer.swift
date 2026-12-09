import Foundation
import Network

/// A tiny HTTP/1.1 server (one request per connection) for the Relay API.
///
/// Listens on every interface but only answers the tailnet (100.64.0.0/10, fd7a:115c:a1e0::/48)
/// and loopback, so it keeps working when Tailscale's address changes; the bearer token is
/// checked by the handler.
final class HTTPServer: @unchecked Sendable {
    struct Request: Sendable {
        var method: String
        var path: String
        var headers: [String: String] // lowercased names
        var body: Data
    }

    struct Response: Sendable {
        var status: Int
        var body: Data = Data()
        var contentType = "application/json"

        static func json(_ data: Data) -> Response { Response(status: 200, body: data) }
        static func status(_ code: Int, _ message: String = "") -> Response {
            Response(status: code, body: Data(message.utf8), contentType: "text/plain; charset=utf-8")
        }
    }

    typealias Handler = @Sendable (Request) async -> Response

    private let listener: NWListener
    private let handler: Handler
    private let queue = DispatchQueue(label: "dev.moti.glucobar.relay.http")
    private static let maxRequestBytes = 64 * 1024

    init(port: UInt16, handler: @escaping Handler) throws {
        listener = try NWListener(using: .tcp, on: NWEndpoint.Port(rawValue: port)!)
        self.handler = handler
    }

    func start(onState: @escaping @Sendable (NWListener.State) -> Void) {
        listener.stateUpdateHandler = onState
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        listener.start(queue: queue)
    }

    private func accept(_ connection: NWConnection) {
        guard Self.isAllowed(connection.endpoint) else {
            connection.cancel()
            return
        }
        connection.start(queue: queue)
        receive(connection, buffer: Data())
        // Drop clients that never finish their request.
        queue.asyncAfter(deadline: .now() + 30) { connection.cancel() }
    }

    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if buffer.count > Self.maxRequestBytes { return self.reply(connection, .status(413)) }
            if let request = Self.parse(buffer) {
                Task {
                    let response = await self.handler(request)
                    self.reply(connection, response)
                }
            } else if isComplete || error != nil {
                connection.cancel()
            } else {
                self.receive(connection, buffer: buffer)
            }
        }
    }

    private func reply(_ connection: NWConnection, _ response: Response) {
        let reason = HTTPURLResponse.localizedString(forStatusCode: response.status).capitalized
        var head = "HTTP/1.1 \(response.status) \(reason)\r\n"
        head += "Content-Type: \(response.contentType)\r\n"
        head += "Content-Length: \(response.body.count)\r\n"
        head += "Connection: close\r\n\r\n"
        connection.send(content: Data(head.utf8) + response.body, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    /// A full request once headers and `Content-Length` bytes of body have arrived.
    static func parse(_ data: Data) -> Request? {
        guard let headerEnd = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: data[..<headerEnd.lowerBound], as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ")
        guard requestLine.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let length = Int(headers["content-length"] ?? "0") ?? 0
        let body = data[headerEnd.upperBound...]
        guard body.count >= length else { return nil }
        let path = String(requestLine[1]).components(separatedBy: "?")[0]
        return Request(method: String(requestLine[0]), path: path, headers: headers, body: Data(body.prefix(length)))
    }

    /// Loopback or a Tailscale address.
    static func isAllowed(_ endpoint: NWEndpoint) -> Bool {
        guard case .hostPort(let host, _) = endpoint else { return false }
        switch host {
        case .ipv4(let a):
            let b = [UInt8](a.rawValue)
            return b[0] == 127 || (b[0] == 100 && (b[1] & 0xC0) == 64)
        case .ipv6(let a):
            let b = [UInt8](a.rawValue)
            if a == .loopback { return true }
            if b[0..<10].allSatisfy({ $0 == 0 }) && b[10] == 0xff && b[11] == 0xff { // IPv4-mapped
                return b[12] == 127 || (b[12] == 100 && (b[13] & 0xC0) == 64)
            }
            return b[0] == 0xfd && b[1] == 0x7a && b[2] == 0x11 && b[3] == 0x5c && b[4] == 0xa1 && b[5] == 0xe0
        default:
            return false
        }
    }
}
