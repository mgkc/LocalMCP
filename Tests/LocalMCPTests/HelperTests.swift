import Foundation
import Testing
@testable import LocalMCP

/// The example helper, built beside the tests.
private final class Here {}
private let helperPath: String = {
    var folder = Bundle(for: Here.self).bundleURL.deletingLastPathComponent()
    if !FileManager.default.fileExists(atPath: folder.appending(path: "localmcp-example-helper").path(percentEncoded: false)) {
        folder = URL(filePath: CommandLine.arguments[0]).deletingLastPathComponent()
    }
    return folder.appending(path: "localmcp-example-helper").path(percentEncoded: false)
}()

/// Runs the helper with `lines` on its stdin; its stdout, in lines.
func runHelper(_ lines: [String], environment: [String: String]) async throws -> [String] {
    try await Task.detached { () throws -> [String] in
        let process = Process()
        process.executableURL = URL(filePath: helperPath)
        process.environment = environment
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        input.fileHandleForWriting.write(Data(lines.map { $0 + "\n" }.joined().utf8))
        try input.fileHandleForWriting.close()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
    }.value
}

private let ping = #"{"jsonrpc":"2.0","id":1,"method":"ping"}"#
private let notification = #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#
private func echo(_ text: String) -> String {
    #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"echo","arguments":{"text":"\#(text)"}}}"#
}

@Suite("The helper")
@MainActor
struct HelperTests {
    @Test("Over the socket, lines pass both ways, as `nc -U` passed them")
    func socket() async throws {
        let path = temporarySocket()
        let server = try MCPSocketServer(path: path, session: echoSession())
        defer { server.stop() }
        let replies = try await runHelper([ping, notification, echo("through the socket")], environment: ["LOCALMCP_SOCKET": path])
        #expect(replies.count == 2, "\(replies)")
        #expect(replies.last?.contains("through the socket") == true)
    }

    @Test("Over HTTP, each line is POSTed with the token; a wrong token is answered with the server's refusal")
    func http() async throws {
        let server = try MCPHTTPServer(port: 0, token: "secret", session: echoSession())
        defer { server.stop() }
        let port = String(server.port)
        let replies = try await runHelper([ping, notification, echo("through http")], environment: ["LOCALMCP_PORT": port, "LOCALMCP_TOKEN": "secret"])
        #expect(replies.count == 2, "\(replies)")
        #expect(replies.last?.contains("through http") == true)
        let refused = try await runHelper([ping], environment: ["LOCALMCP_PORT": port, "LOCALMCP_TOKEN": "wrong"])
        #expect(refused.first?.contains("HTTP 401") == true, "\(refused)")
    }

    @Test("With nothing listening, each request is answered with why; notifications get nothing")
    func explains() async throws {
        let replies = try await runHelper([ping, notification, #"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#],
                                          environment: ["LOCALMCP_SOCKET": "/tmp/localmcp-nothing-\(UUID().uuidString.prefix(6)).sock"])
        #expect(replies.count == 2, "\(replies)")
        let first = try decode(replies.first)
        #expect(first["id"] == .number(1))
        #expect(first["error"]?["message"]?.string?.contains("LocalMCP Example isn't running") == true)
    }

    @Test("Not running but allowed: it starts the app, waits for its server, then bridges")
    func startsTheApp() async throws {
        let path = temporarySocket()
        // `true` stands in for `open -a`; the server comes up a second later, as an app would.
        async let replies = runHelper([ping, echo("after starting")], environment: ["LOCALMCP_SOCKET": path, "LOCALMCP_LAUNCH": "/usr/bin/true"])
        try await Task.sleep(for: .seconds(1))
        let server = try MCPSocketServer(path: path, session: echoSession())
        defer { server.stop() }
        let lines = try await replies
        #expect(lines.count == 2, "\(lines)")
        #expect(lines.last?.contains("after starting") == true)
    }

    @Test("If the app can't be started, each request says so")
    func cantStart() async throws {
        let replies = try await runHelper([ping], environment: ["LOCALMCP_SOCKET": temporarySocket(), "LOCALMCP_LAUNCH": "/usr/bin/false"])
        #expect(try decode(replies.first)["error"]?["message"]?.string?.contains("Couldn't start LocalMCP Example") == true, "\(replies)")
    }
}
