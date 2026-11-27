import AppKit
import Foundation
import Testing
@testable import LocalMCP

/// A free loopback port: one the system chose, released.
@MainActor
func freePort() throws -> UInt16 {
    let probe = try MCPHTTPServer(port: 0, token: "x", session: echoSession())
    defer { probe.stop() }
    return probe.port
}

/// A configuration in a defaults domain and socket folder of its own, removed after.
struct Scratch {
    let configuration: LocalMCPConfiguration
    let domain = "org.example.localmcp-tests.\(UUID().uuidString)"

    init(port: UInt16 = 47_698) {
        let folder = FileManager.default.temporaryDirectory.appending(path: "lm-\(UUID().uuidString.prefix(6))", directoryHint: .isDirectory)
        configuration = LocalMCPConfiguration(name: "test", title: "Test", settingsDomain: domain, socketFolder: folder,
                                              defaultPort: port, settingsLocation: "Settings ▸ Test")
    }

    var defaults: UserDefaults { configuration.defaults }

    func remove() {
        defaults.removePersistentDomain(forName: domain)
        try? FileManager.default.removeItem(at: configuration.socketFolder)
    }
}

@Suite("The server's switches")
@MainActor
struct ServerTests {
    @Test("Both on: one session answers on the socket and over HTTP; each switches off on its own")
    func both() async throws {
        let scratch = Scratch(port: try freePort())
        defer { scratch.remove() }
        let server = LocalMCPServer(configuration: scratch.configuration, session: echoSession)
        defer { server.stopAll() }
        scratch.defaults.set(true, forKey: LocalMCPConfiguration.Key.socket)
        scratch.defaults.set(true, forKey: LocalMCPConfiguration.Key.http)
        server.update()
        #expect(server.socketRunning && server.httpRunning, "\(server.socketProblem ?? "") \(server.httpProblem ?? "")")

        let path = server.socketPath, port = server.port, token = server.token
        let (overSocket, overHTTP) = try await Task.detached { () throws -> (String, String) in
            let fd = try connectUnix(path)
            defer { close(fd) }
            let ping = #"{"jsonrpc":"2.0","id":1,"method":"ping"}"# + "\n"
            _ = Array(ping.utf8).withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            var buffer = [UInt8](repeating: 0, count: 4096)
            let n = read(fd, &buffer, buffer.count)
            let http = try loopback(port: port, post(#"{"jsonrpc":"2.0","id":2,"method":"ping"}"#, port: port, token: token), until: #""id":2"#)
            return (String(decoding: buffer[..<max(0, n)], as: UTF8.self), http)
        }.value
        #expect(overSocket.contains(#""id":1"#))
        #expect(overHTTP.contains("200 OK") && overHTTP.contains(#""id":2"#))

        scratch.defaults.set(false, forKey: LocalMCPConfiguration.Key.socket)
        server.update()
        #expect(!server.socketRunning && server.httpRunning)
        #expect(!FileManager.default.fileExists(atPath: path), "the socket's file goes when it stops")
        scratch.defaults.set(false, forKey: LocalMCPConfiguration.Key.http)
        server.update()
        #expect(!server.socketRunning && !server.httpRunning)
    }

    @Test("A new token restarts HTTP: the old one is refused, the new one works")
    func regenerate() async throws {
        let scratch = Scratch(port: try freePort())
        defer { scratch.remove() }
        let server = LocalMCPServer(configuration: scratch.configuration, session: echoSession)
        defer { server.stopAll() }
        scratch.defaults.set(true, forKey: LocalMCPConfiguration.Key.http)
        server.update()
        let port = server.port, old = server.token
        #expect(old.count == 64)
        server.regenerateToken()
        let new = server.token
        #expect(new != old && server.httpRunning)
        let (refused, accepted) = try await Task.detached { () throws -> (String, String) in
            let ping = #"{"jsonrpc":"2.0","id":1,"method":"ping"}"#
            return (try loopback(port: port, post(ping, port: port, token: old), until: "\r\n\r\n"),
                    try loopback(port: port, post(ping, port: port, token: new), until: #""id":1"#))
        }.value
        #expect(refused.hasPrefix("HTTP/1.1 401"))
        #expect(accepted.hasPrefix("HTTP/1.1 200"))
    }

    @Test("A taken port is a problem to show, not a crash; the socket runs regardless")
    func takenPort() throws {
        let squatter = try MCPHTTPServer(port: 0, token: "x", session: echoSession())
        defer { squatter.stop() }
        let scratch = Scratch(port: squatter.port)
        defer { scratch.remove() }
        let server = LocalMCPServer(configuration: scratch.configuration, session: echoSession)
        defer { server.stopAll() }
        scratch.defaults.set(true, forKey: LocalMCPConfiguration.Key.socket)
        scratch.defaults.set(true, forKey: LocalMCPConfiguration.Key.http)
        server.update()
        #expect(server.socketRunning && !server.httpRunning)
        #expect(server.httpProblem?.contains(String(squatter.port)) == true)
    }

    @Test("One switch and a transport carry over to a switch each, once", arguments: [
        (true, "unix", true, false), (true, "http", false, true), (false, "http", false, false), (true, nil as String?, true, false),
    ])
    func migration(enabled: Bool, transport: String?, socket: Bool, http: Bool) {
        let scratch = Scratch()
        defer { scratch.remove() }
        scratch.defaults.set(enabled, forKey: "assistantServerEnabled")
        if let transport { scratch.defaults.set(transport, forKey: "assistantServerTransport") }
        _ = LocalMCPServer(configuration: scratch.configuration, session: echoSession)
        #expect(scratch.configuration.socketEnabled == socket && scratch.configuration.httpEnabled == http)
        // Once: a later change stays.
        scratch.defaults.set(!socket, forKey: LocalMCPConfiguration.Key.socket)
        _ = LocalMCPServer(configuration: scratch.configuration, session: echoSession)
        #expect(scratch.configuration.socketEnabled == !socket)
    }

    @Test("Nothing saved, nothing migrated")
    func noMigration() {
        let scratch = Scratch()
        defer { scratch.remove() }
        _ = LocalMCPServer(configuration: scratch.configuration, session: echoSession)
        #expect(scratch.defaults.object(forKey: LocalMCPConfiguration.Key.socket) == nil)
        #expect(!scratch.configuration.socketEnabled && !scratch.configuration.httpEnabled)
    }
}
