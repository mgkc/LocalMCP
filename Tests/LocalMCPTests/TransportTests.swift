import Foundation
import Testing
@testable import LocalMCP

func temporarySocket() -> String {
    FileManager.default.temporaryDirectory.appending(path: "lm-\(UUID().uuidString.prefix(8)).sock").path(percentEncoded: false)
}

/// A connected Unix socket, off the main actor.
func connectUnix(_ path: String) throws -> Int32 {
    let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(path.utf8) + [0]) }
    let result = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    guard result == 0 else { throw TestProblem("connect: \(errno)") }
    return fd
}

/// Sends `request` over loopback HTTP to `port` and returns what comes back, up to `until`.
func loopback(port: UInt16, _ request: String, until: String) throws -> String {
    let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
    defer { close(fd) }
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = port.bigEndian
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    let connected = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }
    guard connected == 0 else { throw TestProblem("connect: \(errno)") }
    var timeout = timeval(tv_sec: 5, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    _ = Array(request.utf8).withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
    var received = [UInt8](), buffer = [UInt8](repeating: 0, count: 4096)
    while !String(decoding: received, as: UTF8.self).contains(until) {
        let n = read(fd, &buffer, buffer.count)
        guard n > 0 else { break }
        received += buffer[..<n]
    }
    return String(decoding: received, as: UTF8.self)
}

func post(_ body: String, port: UInt16, token: String = "secret") -> String {
    "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nAuthorization: Bearer \(token)\r\n"
        + "Content-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\n\r\n" + body
}

@Suite("The transports")
@MainActor
struct TransportTests {
    @Test("Lines go both ways over the socket, as `nc -U` passes them; it's this user's alone; stopping removes it")
    func socket() async throws {
        let path = temporarySocket()
        let server = try MCPSocketServer(path: path, session: echoSession())
        defer { server.stop() }
        var info = stat()
        #expect(stat(path, &info) == 0)
        #expect(info.st_mode & 0o777 == 0o600)

        let replies = try await Task.detached { () throws -> [String] in
            let fd = try connectUnix(path)
            defer { close(fd) }
            let lines = #"{"jsonrpc":"2.0","id":1,"method":"ping"}"# + "\n"
                + #"{"jsonrpc":"2.0","method":"notifications/initialized"}"# + "\n"
                + #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"echo","arguments":{"text":"over the socket"}}}"# + "\n"
            _ = Array(lines.utf8).withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            var received = [UInt8](), buffer = [UInt8](repeating: 0, count: 4096)
            while received.filter({ $0 == 10 }).count < 2 {
                let n = read(fd, &buffer, buffer.count)
                guard n > 0 else { break }
                received += buffer[..<n]
            }
            return String(decoding: received, as: UTF8.self).split(separator: "\n").map(String.init)
        }.value
        #expect(replies.count == 2, "a reply each for the ping and the call, none for the notification")
        #expect(try decode(replies.first)["id"] == .number(1))
        #expect(try decode(replies.last)["result"]?["content"]?.array?.first?["text"] == .string("over the socket"))

        server.stop()
        server.stop()
        #expect(stat(path, &info) != 0, "the socket is gone; stopping twice is harmless")
    }

    @Test("A second server leaves a socket another one is serving, which keeps answering")
    func taken() async throws {
        let path = temporarySocket()
        let first = try MCPSocketServer(path: path, session: echoSession())
        defer { first.stop() }
        #expect(throws: MCPSocketServer.Taken.self) { try MCPSocketServer(path: path, session: echoSession()) }
        let reply = try await Task.detached { () throws -> String in
            let fd = try connectUnix(path)
            defer { close(fd) }
            var timeout = timeval(tv_sec: 5, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            let line = #"{"jsonrpc":"2.0","id":7,"method":"ping"}"# + "\n"
            _ = Array(line.utf8).withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            var buffer = [UInt8](repeating: 0, count: 512)
            let n = read(fd, &buffer, buffer.count)
            return n > 0 ? String(decoding: buffer[..<n], as: UTF8.self) : ""
        }.value
        #expect(try decode(reply)["id"] == .number(7), "the first server still has the path")

        // Once it stops, the path is free again.
        first.stop()
        let second = try MCPSocketServer(path: path, session: echoSession())
        second.stop()
    }

    @Test("A socket file nothing answers on, as a crash leaves, is replaced")
    func stale() throws {
        let path = temporarySocket()
        // Bind and close without unlinking: the file stays, nothing listens.
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(path.utf8) + [0]) }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        #expect(bound == 0)
        close(fd)
        #expect(FileManager.default.fileExists(atPath: path))

        let server = try MCPSocketServer(path: path, session: echoSession())
        server.stop()
    }

    @Test("An idle client doesn't hold up the next one, as Claude Desktop's open chat connection did")
    func idleClient() async throws {
        let path = temporarySocket()
        let server = try MCPSocketServer(path: path, session: echoSession())
        defer { server.stop() }
        let reply = try await Task.detached { () throws -> String in
            let idle = try connectUnix(path)
            defer { close(idle) }
            usleep(100_000)
            let active = try connectUnix(path)
            defer { close(active) }
            var timeout = timeval(tv_sec: 5, tv_usec: 0)
            setsockopt(active, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            let ping = #"{"jsonrpc":"2.0","id":7,"method":"ping"}"# + "\n"
            _ = Array(ping.utf8).withUnsafeBytes { write(active, $0.baseAddress, $0.count) }
            var buffer = [UInt8](repeating: 0, count: 4096)
            let n = read(active, &buffer, buffer.count)
            return n > 0 ? String(decoding: buffer[..<n], as: UTF8.self) : ""
        }.value
        #expect(reply.contains(#""id":7"#), "the second client was answered while the first sat idle")
    }

    private func request(_ method: String = "POST", path: String = "/mcp", host: String = "127.0.0.1:4000",
                         origin: String? = nil, token: String? = "secret", body: String = "") -> MCPHTTPServer.Request {
        var headers = ["host": host]
        if let origin { headers["origin"] = origin }
        if let token { headers["authorization"] = "Bearer \(token)" }
        return MCPHTTPServer.Request(method: method, path: path, headers: headers, body: Data(body.utf8))
    }

    private func respond(_ request: MCPHTTPServer.Request) async -> MCPHTTPServer.Response {
        await MCPHTTPServer.respond(to: request, port: 4000, token: "secret", session: echoSession())
    }

    @Test("HTTP requests must name this server and carry the token")
    func httpChecks() async {
        let ping = #"{"jsonrpc":"2.0","id":1,"method":"ping"}"#
        #expect(await respond(request(path: "/other", body: ping)).status == 404)
        #expect(await respond(request(host: "evil.example:4000", body: ping)).status == 403, "DNS rebinding")
        #expect(await respond(request(origin: "https://evil.example", body: ping)).status == 403)
        #expect(await respond(request(token: nil, body: ping)).status == 401)
        #expect(await respond(request(token: "secreT", body: ping)).status == 401)
        #expect(await respond(request("GET")).status == 405)
        #expect(await respond(request(host: "localhost:4000", origin: "http://localhost:4000", body: ping)).status == 200)
        let notification = await respond(request(body: #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#))
        #expect(notification.status == 202 && notification.body.isEmpty)
        let call = await respond(request(body: #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"echo","arguments":{"text":"hi"}}}"#))
        #expect(call.status == 200)
        #expect(call.headers.contains { $0.0 == "Content-Type" && $0.1 == "application/json" })
        #expect((try? JSONDecoder().decode(JSONValue.self, from: call.body))?["result"]?["content"]?.array?.first?["text"] == .string("hi"))
    }

    @Test("Two requests on one kept-alive loopback connection")
    func httpOverLoopback() async throws {
        let server = try MCPHTTPServer(port: 0, token: "secret", session: echoSession())
        defer { server.stop() }
        let port = server.port
        #expect(port != 0)
        let replies = try await Task.detached {
            try loopback(port: port, post(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#, port: port)
                         + post(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"echo","arguments":{"text":"over http"}}}"#, port: port),
                         until: "over http")
        }.value
        #expect(replies.components(separatedBy: "HTTP/1.1 200 OK").count == 3, "two responses")
        #expect(replies.contains(#""text":"over http""#))
    }

    @Test("The HTTP server refuses a port that's taken")
    func httpTakenPort() throws {
        let first = try MCPHTTPServer(port: 0, token: "a", session: echoSession())
        defer { first.stop() }
        #expect(throws: MCPHTTPServer.Failure.self) { try MCPHTTPServer(port: first.port, token: "b", session: echoSession()) }
    }
}
