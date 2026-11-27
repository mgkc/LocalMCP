import Foundation
import Synchronization

// MCP's Streamable HTTP transport, the parts a request/response server needs: the client POSTs each
// JSON-RPC message to one endpoint and gets the reply as `application/json` (202 for a
// notification). No server-initiated stream, so GET is 405. It listens on 127.0.0.1 only, and
// because any local process (or a web page, through DNS rebinding) can reach a loopback port, every
// request must carry the bearer token and a Host and Origin naming this server.
// The same `MCPSession` answers as over the Unix socket (`MCPSocketServer`).

public final class MCPHTTPServer: MCPListener {
    public struct Failure: LocalizedError {
        public var errorDescription: String?
    }

    public struct Request: Sendable {
        public var method: String
        public var path: String
        /// Keyed by lowercased name.
        public var headers: [String: String]
        public var body: Data

        public init(method: String, path: String, headers: [String: String], body: Data) {
            self.method = method
            self.path = path
            self.headers = headers
            self.body = body
        }
    }

    public struct Response: Sendable, Equatable {
        public var status: Int
        public var reason: String
        public var headers: [(String, String)] = []
        public var body = Data()

        public static func == (lhs: Response, rhs: Response) -> Bool {
            lhs.status == rhs.status && lhs.body == rhs.body
                && lhs.headers.map { "\($0.0): \($0.1)" } == rhs.headers.map { "\($0.0): \($0.1)" }
        }

        static func plain(_ status: Int, _ reason: String, _ message: String, headers: [(String, String)] = []) -> Response {
            Response(status: status, reason: reason, headers: [("Content-Type", "text/plain; charset=utf-8")] + headers,
                     body: Data(message.utf8))
        }

        var bytes: [UInt8] {
            var head = "HTTP/1.1 \(status) \(reason)\r\n"
            for (name, value) in headers {
                head += "\(name): \(value)\r\n"
            }
            head += "Content-Length: \(body.count)\r\n\r\n"
            return Array(head.utf8) + body
        }
    }

    /// The endpoint path clients POST to.
    public static let path = "/mcp"
    private static let maximumHeaderBytes = 16_384
    private static let maximumBodyBytes = 4_000_000

    /// The port it's listening on; the one asked for, or the one the system chose for 0.
    public let port: UInt16
    private let listener: Int32

    private final class Clients: Sendable {
        let open = Mutex<Set<Int32>>([])
    }

    private let clients = Clients()
    private let stopped = Mutex(false)

    /// Starts listening on 127.0.0.1:`port`. Pass 0 to let the system choose.
    public init(port: UInt16, token: String, session: MCPSession) throws {
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        guard listener >= 0 else { throw Failure(errorDescription: "No socket: \(String(cString: strerror(errno)))") }
        var on: Int32 = 1
        setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, listen(listener, 8) == 0 else {
            let reason = String(cString: strerror(errno))
            close(listener)
            throw Failure(errorDescription: "Couldn't listen on 127.0.0.1:\(port): \(reason)")
        }

        var chosen = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &chosen) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = getsockname(listener, $0, &length) }
        }
        let actualPort = UInt16(bigEndian: chosen.sin_port)
        self.port = actualPort
        self.listener = listener

        let clients = self.clients
        let thread = Thread {
            while true {
                let client = accept(listener, nil, nil)
                if client < 0 {
                    if errno == EINTR { continue }
                    return
                }
                // A client gone mid-reply must not kill the app with SIGPIPE.
                var on: Int32 = 1
                setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
                clients.open.withLock { _ = $0.insert(client) }
                // Its own thread: an idle keep-alive connection mustn't hold up the others.
                let connection = Thread {
                    Self.serve(client, port: actualPort, token: token, session: session)
                    clients.open.withLock { _ = $0.remove(client) }
                    close(client)
                }
                connection.name = "MCP HTTP client"
                connection.start()
            }
        }
        thread.name = "MCP HTTP listener"
        thread.start()
    }

    /// Stops listening and hangs up on everyone connected. Once, as `MCPSocketServer.stop()` explains.
    public func stop() {
        guard stopped.withLock({ was in defer { was = true }; return !was }) else { return }
        shutdown(listener, SHUT_RDWR)
        close(listener)
        clients.open.withLock { $0.forEach { shutdown($0, SHUT_RDWR) } }
    }

    /// Answers requests on one connection until the client closes it or asks to.
    private static func serve(_ client: Int32, port: UInt16, token: String, session: MCPSession) {
        let reader = SocketReader(client)
        while true {
            let response: Response
            let request: Request?
            do {
                request = try read(reader)
                guard let request else { return }
                response = waitFor { await respond(to: request, port: port, token: token, session: session) }
            } catch let failure as Failure {
                _ = MCPSocketServer.write(Response.plain(400, "Bad Request", failure.errorDescription ?? "").bytes, to: client)
                return
            } catch {
                return
            }
            guard MCPSocketServer.write(response.bytes, to: client) else { return }
            if request?.headers["connection"]?.lowercased() == "close" { return }
        }
    }

    /// One request off the connection, or `nil` if it closed between requests.
    static func read(_ reader: SocketReader) throws -> Request? {
        var head: [UInt8] = []
        while !head.suffix(4).elementsEqual([13, 10, 13, 10]) {
            guard let byte = reader.nextByte() else {
                if head.isEmpty { return nil }
                throw Failure(errorDescription: "The request ended in its headers.")
            }
            head.append(byte)
            guard head.count <= maximumHeaderBytes else { throw Failure(errorDescription: "The headers are too long.") }
        }

        var lines = String(decoding: head, as: UTF8.self).components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ")
        guard requestLine.count >= 2 else { throw Failure(errorDescription: "That isn't an HTTP request.") }

        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            headers[name] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }

        if headers["transfer-encoding"] != nil {
            throw Failure(errorDescription: "Send the body with a Content-Length, not chunked.")
        }
        let length = Int(headers["content-length"] ?? "0") ?? -1
        guard (0...maximumBodyBytes).contains(length) else { throw Failure(errorDescription: "Bad Content-Length.") }
        var body: [UInt8] = []
        body.reserveCapacity(length)
        while body.count < length {
            guard let byte = reader.nextByte() else { throw Failure(errorDescription: "The body ended early.") }
            body.append(byte)
        }
        return Request(method: String(requestLine[0]), path: String(requestLine[1]), headers: headers, body: Data(body))
    }

    /// The response to one request: checked for path, host, origin, and token, then answered by `session`.
    public static func respond(to request: Request, port: UInt16, token: String, session: MCPSession) async -> Response {
        let path = request.path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? request.path
        guard path == Self.path else {
            return .plain(404, "Not Found", "The MCP endpoint is \(Self.path).")
        }

        // DNS rebinding: a page on another site that resolves to 127.0.0.1 still sends its own Host and Origin.
        let hosts = ["127.0.0.1:\(port)", "localhost:\(port)"]
        guard let host = request.headers["host"]?.lowercased(), hosts.contains(host) else {
            return .plain(403, "Forbidden", "Unexpected Host.")
        }
        if let origin = request.headers["origin"]?.lowercased(), !hosts.map({ "http://\($0)" }).contains(origin) {
            return .plain(403, "Forbidden", "Unexpected Origin.")
        }

        guard let authorization = request.headers["authorization"], constantTimeEqual(authorization, "Bearer \(token)") else {
            return .plain(401, "Unauthorized", "The app's Settings show the token to send.",
                          headers: [("WWW-Authenticate", "Bearer")])
        }

        guard request.method == "POST" else {
            return .plain(405, "Method Not Allowed", "POST JSON-RPC messages to \(Self.path).", headers: [("Allow", "POST")])
        }
        guard let message = String(data: request.body, encoding: .utf8) else {
            return .plain(400, "Bad Request", "The body isn't UTF-8.")
        }
        guard let reply = await session.handle(message) else {
            return Response(status: 202, reason: "Accepted")
        }
        return Response(status: 200, reason: "OK", headers: [("Content-Type", "application/json")], body: Data(reply.utf8))
    }

    /// Compares without returning early, so the time taken doesn't hint at how much of a guessed token was right.
    private static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8)
        let y = Array(b.utf8)
        guard x.count == y.count else { return false }
        return zip(x, y).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }
}
