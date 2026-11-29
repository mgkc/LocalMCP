import AppKit
import Foundation
import Observation

/// An app's MCP server, as its Settings say: a Unix socket, localhost HTTP, both, or neither, each
/// started and stopped on its own (`update`). One session answers both. Off by default: whether
/// assistants on this Mac may use the app is the user's choice. Settings change through the app's
/// defaults (`LocalMCPConfiguration.Key`); call `update` after.
@MainActor
@Observable
public final class LocalMCPServer {
    public let configuration: LocalMCPConfiguration
    @ObservationIgnored private let makeSession: @MainActor () -> MCPSession
    @ObservationIgnored private var session: MCPSession?

    public private(set) var socketRunning = false
    public private(set) var httpRunning = false
    /// Why a transport that's on isn't running (a taken port, a path too long), or `nil`.
    public private(set) var socketProblem: String?
    public private(set) var httpProblem: String?

    @ObservationIgnored private var socket: MCPSocketServer?
    @ObservationIgnored private var http: MCPHTTPServer?
    /// What the HTTP server was started with, to tell when Settings changed it.
    @ObservationIgnored private var httpStartedWith: (port: UInt16, token: String)?
    @ObservationIgnored private var observingQuit = false

    /// `session` makes the session that answers, once, when a transport first starts: the app's
    /// tools and instructions.
    public init(configuration: LocalMCPConfiguration, session: @escaping @MainActor () -> MCPSession) {
        self.configuration = configuration
        makeSession = session
        configuration.migrateLegacySettings()
    }

    public var socketPath: String { configuration.socketPath }
    public var port: UInt16 { configuration.port }
    public var endpoint: String { "http://127.0.0.1:\(port)\(MCPHTTPServer.path)" }

    /// The bearer token HTTP clients send. Made once (32 random bytes, hex), kept in the app's
    /// defaults (where the helper reads it), and replaced by `regenerateToken`.
    public var token: String {
        let saved = configuration.savedToken
        if saved.count >= 32 { return saved }
        let token = Self.newToken()
        configuration.defaults.set(token, forKey: LocalMCPConfiguration.Key.token)
        return token
    }

    /// The helper inside this app (`Contents/Helpers/<helperName>.app`): what clients run as their
    /// stdio server. `nil` in a copy built without it.
    public var helperPath: String? {
        let name = configuration.helperName
        let url = Bundle.main.bundleURL.appending(path: "Contents/Helpers/\(name).app/Contents/MacOS/\(name)")
        return FileManager.default.isExecutableFile(atPath: url.path(percentEncoded: false)) ? url.path(percentEncoded: false) : nil
    }

    /// The command that adds this server to Claude Code: the helper; without it, `nc -U` the
    /// socket if it's on, else HTTP with the token.
    public var claudeCommand: String {
        let name = configuration.name
        if let helperPath { return "claude mcp add \(name) -- \"\(helperPath)\"" }
        if configuration.socketEnabled || !configuration.httpEnabled {
            return "claude mcp add \(name) -- /bin/sh -c 'exec /usr/bin/nc -U \"\(socketPath)\"'"
        }
        return "claude mcp add --transport http \(name) \(endpoint) --header \"Authorization: Bearer \(token)\""
    }

    /// Starts and stops each transport as Settings say, restarting HTTP when its port or token changed.
    public func update() {
        let wantSocket = configuration.socketEnabled, wantHTTP = configuration.httpEnabled
        if !wantSocket, let socket {
            socket.stop()
            self.socket = nil
        }
        let wanted = wantHTTP ? (port: port, token: token) : nil
        if let http, wanted == nil || wanted?.port != httpStartedWith?.port || wanted?.token != httpStartedWith?.token {
            http.stop()
            self.http = nil
            httpStartedWith = nil
        }
        if wantSocket, socket == nil {
            do {
                try FileManager.default.createDirectory(at: configuration.socketFolder, withIntermediateDirectories: true)
                socket = try MCPSocketServer(path: socketPath, session: currentSession())
                socketProblem = nil
            } catch is MCPSocketServer.Taken {
                let title = configuration.title
                socketProblem = "Another copy of \(title) has the assistant connection. Quit it, then turn this off and on."
            } catch {
                socketProblem = error.localizedDescription
            }
        }
        if let wanted, http == nil {
            do {
                http = try MCPHTTPServer(port: wanted.port, token: wanted.token, session: currentSession())
                httpStartedWith = wanted
                httpProblem = nil
            } catch {
                httpProblem = error.localizedDescription
            }
        }
        if !wantSocket { socketProblem = nil }
        if !wantHTTP { httpProblem = nil }
        socketRunning = socket != nil
        httpRunning = http != nil
        if (socketRunning || httpRunning), !observingQuit {
            observingQuit = true
            NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.stopAll() }
            }
        }
    }

    /// Replaces the token, which disconnects HTTP clients until they're given the new one (the
    /// helper reads it afresh on each request).
    public func regenerateToken() {
        configuration.defaults.set(Self.newToken(), forKey: LocalMCPConfiguration.Key.token)
        update()
    }

    /// Stops both, as when the app quits (the socket's file goes with it).
    public func stopAll() {
        socket?.stop()
        http?.stop()
        socket = nil
        http = nil
        httpStartedWith = nil
        socketRunning = false
        httpRunning = false
    }

    private func currentSession() -> MCPSession {
        if let session { return session }
        let made = makeSession()
        session = made
        return made
    }

    private static func newToken() -> String {
        var generator = SystemRandomNumberGenerator()
        return (0..<32).map { _ in String(format: "%02x", UInt8.random(in: 0...255, using: &generator)) }.joined()
    }
}
