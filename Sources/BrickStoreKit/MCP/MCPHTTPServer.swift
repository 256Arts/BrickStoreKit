#if os(macOS)
import Foundation
import Network

// MARK: - HTTP messages

/// An HTTP/1.1 request as the MCP transports need it.
struct HTTPRequest: Hashable, Sendable {
    var method: String
    /// Path and query, e.g. `/message?sessionId=…`.
    var target: String
    var version: String
    /// Lowercased names.
    var headers: [String: String]
    var body: Data

    var path: String { String(target.prefix { $0 != "?" }) }

    var queryItems: [String: String] {
        guard let components = URLComponents(string: target) else { return [:] }
        return Dictionary((components.queryItems ?? []).map { ($0.name, $0.value ?? "") }) { $1 }
    }

    /// HTTP/1.1 keeps the connection open unless asked not to; HTTP/1.0 closes unless asked to keep it.
    var keepsAlive: Bool {
        let connection = headers["connection"]?.lowercased() ?? ""
        return version == "HTTP/1.0" ? connection.contains("keep-alive") : !connection.contains("close")
    }
}

struct HTTPResponse: Sendable {
    var status: Int
    var headers: [(String, String)] = []
    var body = Data()

    static func json(_ body: Data) -> HTTPResponse {
        HTTPResponse(status: 200, headers: [("Content-Type", "application/json")], body: body)
    }

    static func status(_ status: Int, _ message: String? = nil, headers: [(String, String)] = []) -> HTTPResponse {
        let text = message ?? HTTPURLResponse.localizedString(forStatusCode: status).capitalized
        return HTTPResponse(status: status, headers: [("Content-Type", "text/plain; charset=utf-8")] + headers, body: Data(text.utf8))
    }

    func serialized(keepAlive: Bool) -> Data {
        var head = "HTTP/1.1 \(status) \(Self.reason(status))\r\n"
        for (name, value) in headers { head += "\(name): \(value)\r\n" }
        head += "Content-Length: \(body.count)\r\n"
        head += "Connection: \(keepAlive ? "keep-alive" : "close")\r\n\r\n"
        return Data(head.utf8) + body
    }

    static func reason(_ status: Int) -> String {
        switch status {
        case 100: "Continue"
        case 200: "OK"
        case 202: "Accepted"
        case 204: "No Content"
        case 400: "Bad Request"
        case 403: "Forbidden"
        case 404: "Not Found"
        case 405: "Method Not Allowed"
        case 411: "Length Required"
        case 413: "Content Too Large"
        case 415: "Unsupported Media Type"
        case 431: "Request Header Fields Too Large"
        case 501: "Not Implemented"
        default: HTTPURLResponse.localizedString(forStatusCode: status).capitalized
        }
    }
}

/// Incremental HTTP/1.1 request parsing over a connection's receive buffer.
enum HTTPParser {
    static let maxHeaderSize = 64 * 1024
    static let maxBodySize = 32 * 1024 * 1024

    enum Result: Equatable {
        /// Needs more bytes. `expectsContinue`: the headers are in and the client waits for `100 Continue`.
        case incomplete(expectsContinue: Bool)
        case request(HTTPRequest, consumed: Int)
        /// Unparseable or unsupported: answer with this status and close.
        case invalid(Int)
    }

    static func parse(_ buffer: Data) -> Result {
        let separator = Data("\r\n\r\n".utf8)
        guard let headerEnd = buffer.firstRange(of: separator) else {
            return buffer.count > maxHeaderSize ? .invalid(431) : .incomplete(expectsContinue: false)
        }
        guard headerEnd.lowerBound - buffer.startIndex <= maxHeaderSize else { return .invalid(431) }
        guard let head = String(data: buffer[buffer.startIndex ..< headerEnd.lowerBound], encoding: .utf8) else { return .invalid(400) }
        var lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ", omittingEmptySubsequences: true)
        guard requestLine.count == 3, requestLine[2].hasPrefix("HTTP/1.") else { return .invalid(400) }

        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { return .invalid(400) }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[name] = headers[name].map { "\($0), \(value)" } ?? value
        }
        if let encoding = headers["transfer-encoding"], encoding.lowercased() != "identity" { return .invalid(411) }
        let length: Int
        if let value = headers["content-length"] {
            guard let n = Int(value), n >= 0 else { return .invalid(400) }
            guard n <= maxBodySize else { return .invalid(413) }
            length = n
        } else {
            length = 0
        }
        let bodyStart = headerEnd.upperBound
        guard buffer.endIndex - bodyStart >= length else {
            return .incomplete(expectsContinue: headers["expect"]?.lowercased() == "100-continue")
        }
        let request = HTTPRequest(method: String(requestLine[0]).uppercased(), target: String(requestLine[1]),
                                  version: String(requestLine[2]), headers: headers,
                                  body: Data(buffer[bodyStart ..< bodyStart + length]))
        return .request(request, consumed: bodyStart + length - buffer.startIndex)
    }
}

// MARK: - Request origin

enum LoopbackCheck {
    /// Whether a `Host`/`Origin` authority (`localhost:45111`, `[::1]:45111`, `127.0.0.1`) names this machine.
    static func isLocal(authority: String) -> Bool {
        guard let host = URLComponents(string: "//" + authority)?.host?.lowercased(), !host.isEmpty else { return false }
        let bare = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
        if bare == "localhost" || bare.hasSuffix(".localhost") { return true }
        if let v4 = IPv4Address(bare) { return v4.isLoopback }
        if let v6 = IPv6Address(bare) { return v6.isLoopback || v6.asIPv4?.isLoopback == true }
        return false
    }

    /// Blocks web pages from driving the server: a request whose Origin or Host names another host
    /// (cross-origin or DNS-rebinding) is refused. Clients that send neither are fine.
    static func allows(_ request: HTTPRequest) -> Bool {
        if let origin = request.headers["origin"], origin != "null" {
            guard let authority = URLComponents(string: origin).flatMap({ components in
                components.host.map { host in components.port.map { "\(host):\($0)" } ?? host }
            }), isLocal(authority: authority) else { return false }
        } else if request.headers["origin"] == "null" {
            return false
        }
        if let host = request.headers["host"], !isLocal(authority: host) { return false }
        return true
    }

    static func isLoopback(_ endpoint: NWEndpoint?) -> Bool {
        guard case let .hostPort(host, _) = endpoint else { return false }
        switch host {
        case let .ipv4(address): return address.isLoopback
        case let .ipv6(address): return address.isLoopback || address.asIPv4?.isLoopback == true
        case let .name(name, _): return name == "localhost"
        @unknown default: return false
        }
    }
}

// MARK: - Server

/// A small HTTP server on the loopback interface that carries MCP JSON-RPC messages, like
/// BrickStore's `McpServer`:
///
/// - Streamable HTTP (MCP 2025-03-26+): `POST /` (or `/mcp`) with a JSON-RPC message, answered in the
///   response body; `202` for notifications. No server-initiated stream, so `GET` is `405`.
/// - HTTP+SSE (MCP 2024-11-05): `GET /sse` opens an event stream whose `endpoint` event names
///   `/message?sessionId=…`; JSON-RPC posted there is answered as `message` events on the stream.
///
/// Built on Network's structured-concurrency API instead of the MCP Swift SDK: that SDK has no HTTP
/// listener (it expects a web framework), and the protocol surface BrickStore needs is four methods.
public final class MCPHTTPServer: Sendable {
    public typealias Handler = @Sendable (Data) async -> Data?

    let handler: Handler
    let sessions = EventStreamSessions()

    public init(handler: @escaping Handler) {
        self.handler = handler
    }

    /// Listens on `port` (0 = any free port) until cancelled or the listener fails (e.g. the port is
    /// in use). `onReady` gets the bound port.
    public func run(port: UInt16, onReady: @escaping @Sendable (UInt16) -> Void = { _ in }) async throws {
        let nwPort = NWEndpoint.Port(rawValue: port) ?? .any
        let listener = try NetworkListener(using: .parameters { TCP() }
            .localPort(nwPort)
            .requiredInterfaceType(.loopback))
        listener.onStateUpdate { listener, state in
            if case .ready = state { onReady(listener.port?.rawValue ?? port) }
        }
        try await listener.run { [self] connection in
            await serve(connection)
        }
    }

    // MARK: Connections

    func serve(_ connection: NetworkConnection<TCP>) async {
        guard LoopbackCheck.isLoopback(connection.remoteEndpoint) else { return }
        var buffer = Data()
        var sentContinue = false
        while !Task.isCancelled {
            switch HTTPParser.parse(buffer) {
            case let .incomplete(expectsContinue):
                if expectsContinue, !sentContinue {
                    sentContinue = true
                    guard (try? await connection.send(Data("HTTP/1.1 100 Continue\r\n\r\n".utf8))) != nil else { return }
                }
                guard let (data, metadata) = try? await connection.receive(atLeast: 1, atMost: 256 * 1024), !data.isEmpty else { return }
                buffer.append(data)
                if metadata.endOfStream, case .incomplete = HTTPParser.parse(buffer) { return }
            case let .invalid(status):
                _ = try? await connection.send(HTTPResponse.status(status).serialized(keepAlive: false))
                return
            case let .request(request, consumed):
                buffer = Data(buffer.dropFirst(consumed))
                sentContinue = false
                switch await route(request) {
                case let .response(response):
                    let keepAlive = request.keepsAlive
                    guard (try? await connection.send(response.serialized(keepAlive: keepAlive))) != nil, keepAlive else { return }
                case let .eventStream(id, events):
                    await stream(events, session: id, on: connection)
                    return
                }
            }
        }
    }

    enum Routed {
        case response(HTTPResponse)
        case eventStream(String, AsyncStream<Data>)
    }

    func route(_ request: HTTPRequest) async -> Routed {
        guard LoopbackCheck.allows(request) else { return .response(.status(403)) }
        switch (request.method, request.path) {
        case ("POST", "/"), ("POST", "/mcp"):
            guard let response = await handler(request.body) else { return .response(HTTPResponse(status: 202)) }
            return .response(.json(response))
        case ("GET", "/sse"):
            let (id, events) = await sessions.open()
            return .eventStream(id, events)
        case ("POST", "/message"):
            guard let id = request.queryItems["sessionId"], await sessions.contains(id) else {
                return .response(.status(404, "Unknown session: open /sse first"))
            }
            if let response = await handler(request.body) {
                await sessions.send(Self.event("message", response), to: id)
            }
            return .response(.status(202, "Accepted"))
        case (_, "/"), (_, "/mcp"):
            return .response(.status(405, headers: [("Allow", "POST")]))
        case (_, "/sse"):
            return .response(.status(405, headers: [("Allow", "GET")]))
        case (_, "/message"):
            return .response(.status(405, headers: [("Allow", "POST")]))
        default:
            return .response(.status(404))
        }
    }

    static func event(_ name: String, _ data: Data) -> Data {
        Data("event: \(name)\ndata: ".utf8) + data + Data("\n\n".utf8)
    }

    /// Writes the session's events until the client goes away (or the server stops).
    func stream(_ events: AsyncStream<Data>, session id: String, on connection: NetworkConnection<TCP>) async {
        let head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\n"
            + "Connection: keep-alive\r\nX-Accel-Buffering: no\r\n\r\n"
        let endpoint = Self.event("endpoint", Data("/message?sessionId=\(id)".utf8))
        if (try? await connection.send(Data(head.utf8) + endpoint)) != nil {
            await withTaskGroup { group in
                group.addTask {
                    for await event in events {
                        guard (try? await connection.send(event)) != nil else { return }
                    }
                }
                group.addTask {
                    // The client sends nothing more: a receive ending means it disconnected.
                    while !Task.isCancelled {
                        guard let (data, metadata) = try? await connection.receive(atLeast: 1, atMost: 4096),
                              !data.isEmpty, !metadata.endOfStream else { return }
                    }
                }
                await group.next()
                group.cancelAll()
            }
        }
        await sessions.close(id)
    }
}

/// Open HTTP+SSE sessions: id → the stream feeding that client's `GET /sse` connection.
actor EventStreamSessions {
    private var continuations: [String: AsyncStream<Data>.Continuation] = [:]

    func open() -> (String, AsyncStream<Data>) {
        let id = UUID().uuidString.lowercased()
        let (stream, continuation) = AsyncStream.makeStream(of: Data.self)
        continuations[id] = continuation
        return (id, stream)
    }

    func contains(_ id: String) -> Bool { continuations[id] != nil }

    func send(_ event: Data, to id: String) {
        continuations[id]?.yield(event)
    }

    func close(_ id: String) {
        continuations.removeValue(forKey: id)?.finish()
    }

    var count: Int { continuations.count }
}
#endif
