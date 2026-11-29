import Foundation
import LocalMCP

// What an app's helper target runs: an MCP stdio server that forwards to the running app, which
// hosts the real one (`LocalMCPServer`). Clients (Claude Code, Claude Desktop, an .mcpb bundle)
// run the helper rather than `nc -U`: lines pass through unchanged both ways, over the socket if
// it's on, else over localhost HTTP with the token. When it can't connect, it answers every
// request with why (the app isn't running, or its server is off), where `nc` only fails and the
// client says the server didn't start. If the app isn't running but a switch says assistants may
// use it, it starts the app first and waits for its server (`launcher`). An app's helper target is a background-only app, embedded in the app's
// `Contents/Helpers` and signed with it, whose `main.swift` is one call:
//
//     await LocalMCPHelper.run(configuration)
//
// For tests, `LOCALMCP_SOCKET`, or `LOCALMCP_PORT` with `LOCALMCP_TOKEN`, point it at another server.

public enum LocalMCPHelper {
    /// Forwards stdin and stdout to the app's server until either side closes, then exits.
    public static func run(_ configuration: LocalMCPConfiguration) async -> Never {
        let environment = ProcessInfo.processInfo.environment
        let socketPath = environment["LOCALMCP_SOCKET"].flatMap { $0.isEmpty ? nil : $0 }
        let testPort = environment["LOCALMCP_PORT"].flatMap(UInt16.init)
        let testToken = environment["LOCALMCP_TOKEN"]
        let overridden = socketPath != nil || testPort != nil

        let port = testPort ?? configuration.port
        // Connects and bridges (never returning) if the app answers; returns if it doesn't.
        func attempt() async {
            // The socket first: it's the app's own, no token to read.
            if overridden ? socketPath != nil : configuration.socketEnabled, let fd = connect(socketPath ?? configuration.socketPath) {
                bridge(fd)
            }
            if overridden ? testPort != nil : configuration.httpEnabled, localhostIsListening(port) {
                await bridgeHTTP(port: port, title: configuration.title) { testToken ?? configuration.savedToken }
            }
        }
        await attempt()

        let title = configuration.title
        let allowed = overridden || configuration.socketEnabled || configuration.httpEnabled
        // Not answering, but a switch is on: the app isn't running, so start it and wait for its
        // server. (Answering a client's first request with an error made Claude Desktop drop the
        // server for the session.) With both switches off, assistants weren't let in: don't.
        if allowed, let launch = launcher(environment) {
            guard launch() else { explainForever("Couldn't start \(title). Open it, then reconnect.") }
            log("started \(title); waiting for its assistant server")
            for _ in 0..<50 {
                try? await Task.sleep(for: .milliseconds(200))
                await attempt()
            }
            explainForever("\(title) started, but its assistant server didn't answer. Check \(configuration.settingsLocation), then reconnect.")
        }
        explainForever(allowed
            ? "\(title) isn't running. Open it, then reconnect."
            : "\(configuration.possessiveTitle) assistant server is off (or \(title) isn't running). Open \(title) and turn it on in "
                + "\(configuration.settingsLocation), then reconnect.")
    }

    /// How to start the app: `open -g -a` on the app this helper is inside (its own copy, not
    /// another with the same bundle ID; in the background, so the client stays in front), or, for
    /// tests, the command in `LOCALMCP_LAUNCH`. `nil` when the helper isn't inside an app. Launch
    /// Services ignores NSWorkspace's launches from a sandboxed helper, but running `open` works
    /// (tried in Signs, 2026-11-28).
    private static func launcher(_ environment: [String: String]) -> (() -> Bool)? {
        if let command = environment["LOCALMCP_LAUNCH"], !command.isEmpty {
            return { run(URL(filePath: command), []) }
        }
        guard let app = enclosingApp else { return nil }
        return { run(URL(filePath: "/usr/bin/open"), ["-g", "-a", app.path(percentEncoded: false)]) }
    }

    /// The app whose `Contents/Helpers` this helper is in.
    private static var enclosingApp: URL? {
        let helpers = Bundle.main.bundleURL.deletingLastPathComponent()
        let contents = helpers.deletingLastPathComponent()
        let app = contents.deletingLastPathComponent()
        guard Bundle.main.bundleURL.pathExtension == "app", helpers.lastPathComponent == "Helpers",
              contents.lastPathComponent == "Contents", app.pathExtension == "app" else { return nil }
        return app
    }

    /// Runs `executable` to the end; whether it succeeded.
    private static func run(_ executable: URL, _ arguments: [String]) -> Bool {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.standardOutput = FileHandle.standardError
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        } catch {
            log("couldn't run \(executable.path(percentEncoded: false)): \(error.localizedDescription)")
            return false
        }
    }

    private static func log(_ message: String) {
        FileHandle.standardError.write(Data("\(ProcessInfo.processInfo.processName): \(message)\n".utf8))
    }

    private static func send(_ line: String) {
        FileHandle.standardOutput.write(Data((line + "\n").utf8))
    }

    private static func connect(_ path: String) -> Int32? {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8) + [0]
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { return nil }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard connected == 0 else {
            close(fd)
            return nil
        }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        return fd
    }

    /// Whether something is listening on the loopback port.
    private static func localhostIsListening(_ port: UInt16) -> Bool {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        } == 0
    }

    /// The `id` of a request, or `nil` for a notification.
    private static func requestID(_ line: String) -> JSONValue? {
        guard let message = try? JSONDecoder().decode(JSONValue.self, from: Data(line.utf8)) else { return nil }
        return message["id"]
    }

    private static func errorReply(id: JSONValue, message: String) -> String {
        let reply: JSONValue = ["jsonrpc": "2.0", "id": id, "error": ["code": -32000, "message": .string(message)]]
        return (try? String(decoding: JSONEncoder().encode(reply), as: UTF8.self)) ?? ""
    }

    /// Answers every request with `message`, so the client shows why rather than just that it failed.
    private static func explainForever(_ message: String) -> Never {
        log(message)
        while let line = readLine() {
            if !line.isEmpty, let id = requestID(line) { send(errorReply(id: id, message: message)) }
        }
        exit(1)
    }

    /// stdin to the socket and the socket to stdout, until either side closes.
    private static func bridge(_ fd: Int32) -> Never {
        let upstream = Thread {
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while true {
                let n = read(STDIN_FILENO, &buffer, buffer.count)
                if n < 0, errno == EINTR { continue }
                guard n > 0 else { break }
                var sent = 0
                while sent < n {
                    let written = buffer.withUnsafeBytes { write(fd, $0.baseAddress! + sent, n - sent) }
                    if written < 0, errno == EINTR { continue }
                    guard written > 0 else { exit(0) }
                    sent += written
                }
            }
            // The client hung up: tell the app, then wait for its last replies below.
            shutdown(fd, SHUT_WR)
        }
        upstream.start()

        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let n = read(fd, &buffer, buffer.count)
            if n < 0, errno == EINTR { continue }
            guard n > 0 else { break }
            FileHandle.standardOutput.write(Data(buffer[..<n]))
        }
        exit(0)
    }

    /// Each stdin line POSTed to the app's endpoint; each reply written back as a line. The token
    /// is read for each request, so a regenerated one takes effect without restarting the client.
    private static func bridgeHTTP(port: UInt16, title: String, token: () -> String) async -> Never {
        let endpoint = URL(string: "http://127.0.0.1:\(port)\(MCPHTTPServer.path)")!
        while let line = readLine() {
            guard !line.isEmpty else { continue }
            var request = URLRequest(url: endpoint)
            request.httpMethod = "POST"
            request.httpBody = Data(line.utf8)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
            request.setValue("Bearer \(token())", forHTTPHeaderField: "Authorization")
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                switch status {
                case 200:
                    send(String(decoding: data, as: UTF8.self))
                case 202:
                    break
                default:
                    let reason = String(decoding: data, as: UTF8.self)
                    log("HTTP \(status): \(reason)")
                    if let id = requestID(line) { send(errorReply(id: id, message: "\(title) answered HTTP \(status): \(reason)")) }
                }
            } catch {
                log("lost \(title): \(error.localizedDescription)")
                if let id = requestID(line) { send(errorReply(id: id, message: "\(title) isn't answering. Is it still running?")) }
            }
        }
        exit(0)
    }
}
