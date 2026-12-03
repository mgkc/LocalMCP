import AppKit
import LocalMCP
import SwiftUI

/// The server's part of an app's Settings, as rows for a `Form`: two separate switches, each
/// saying what it's for — the Unix socket the helper connects to, and localhost HTTP for other
/// clients (either, both, or neither; both off is off) — the port and token when HTTP is on, the command
/// that adds it to Claude Code, and Claude Desktop's bundle. Put them in a section of the app's own.
/// The heading and each switch are rows of their own: the heading as a label beside the switches set
/// the label column's width, and in a 460-point columns form it was clipped on the left and pushed
/// the switches off the right.
public struct LocalMCPSettings: View {
    private let server: LocalMCPServer
    private let heading: String
    private let note: String?
    private let bundle: ClaudeDesktopBundle?

    @AppStorage private var socket: Bool
    @AppStorage private var http: Bool
    @AppStorage private var port: Int
    @AppStorage private var token: String
    @State private var bundleProblem: String?

    /// `heading` says what turning it on lets assistants do ("Let AI assistants see open models");
    /// `note`, under the command, what they can and can't change. Without `bundle`, no Claude Desktop row.
    public init(server: LocalMCPServer, heading: String, note: String? = nil, bundle: ClaudeDesktopBundle? = nil) {
        self.server = server
        self.heading = heading
        self.note = note
        self.bundle = bundle
        let store = server.configuration.defaults
        _socket = AppStorage(wrappedValue: false, LocalMCPConfiguration.Key.socket, store: store)
        _http = AppStorage(wrappedValue: false, LocalMCPConfiguration.Key.http, store: store)
        _port = AppStorage(wrappedValue: Int(server.configuration.defaultPort), LocalMCPConfiguration.Key.port, store: store)
        _token = AppStorage(wrappedValue: "", LocalMCPConfiguration.Key.token, store: store)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(heading + " (MCP)")
            Text("Two separate ways in. Turn on either or both.").font(.caption).foregroundStyle(.secondary)
        }
        .fixedSize(horizontal: false, vertical: true)
        Toggle(isOn: $socket) {
            Text("Through \(server.configuration.possessiveTitle) helper (Claude Code, Claude Desktop)")
            Text("A private connection only your Mac account can use (a Unix socket). The assistant starts the helper, and the helper connects here.")
        }
        .onChange(of: socket) { server.update() }
        status(running: server.socketRunning, on: socket, problem: server.socketProblem)
        Toggle(isOn: $http) {
            Text("Over HTTP on this Mac (other assistants)")
            Text("For MCP clients that take a web address: \(server.endpoint). Only this Mac can reach it, and clients must send the token below.")
        }
        .onChange(of: http) { server.update() }
        status(running: server.httpRunning, on: http, problem: server.httpProblem)
        if http {
            TextField("Port", value: $port, format: .number.grouping(.never))
                .onSubmit { server.update() }
            LabeledContent("Token") {
                HStack {
                    Text(token.prefix(8) + "…").monospaced()
                    Button("Regenerate") { server.regenerateToken() }
                }
            }
            .help("HTTP clients send it as a bearer token; the helper reads it itself")
        }
        if server.socketRunning || server.httpRunning {
            VStack(alignment: .leading, spacing: 6) {
                Text("Add it to Claude Code with:").font(.caption).foregroundStyle(.secondary)
                HStack(alignment: .top) {
                    Text(server.claudeCommand).font(.caption.monospaced()).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Copy", systemImage: "doc.on.doc") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(server.claudeCommand, forType: .string)
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                }
                if let note { Text(note).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            }
        }
        if let bundle, let helper = server.helperPath {
            LabeledContent("Claude Desktop") {
                HStack {
                    Button("Open in Claude Desktop") { run { try bundle.openInClaudeDesktop(helperPath: helper) } }
                    Button("Save…") { run { try bundle.save(helperPath: helper) } }
                }
            }
            if let bundleProblem {
                Label(bundleProblem, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func status(running: Bool, on: Bool, problem: String?) -> some View {
        if let problem {
            Label(problem, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.secondary)
        } else if on, running {
            Text("On").font(.caption).foregroundStyle(.secondary)
        }
    }

    private func run(_ action: () throws -> Void) {
        do {
            try action()
            bundleProblem = nil
        } catch {
            bundleProblem = error.localizedDescription
        }
    }
}
