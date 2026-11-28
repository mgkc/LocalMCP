import Foundation

/// What an app and its helper agree on: names, where the app keeps its settings and its socket,
/// and the HTTP port it listens on by default. An app passes the same values to its server
/// (`LocalMCPServer`) and, in its helper target, to `LocalMCPHelper.run`.
public struct LocalMCPConfiguration: Sendable {
    /// The server's id, and the name clients know it by: "model-primer".
    public var name: String
    /// What people call the app: "Model Primer".
    public var title: String
    /// The helper target's product, embedded in the app's `Contents/Helpers`: "model-primer-mcp".
    public var helperName: String
    /// The defaults domain the app keeps its settings in, where the helper reads them: the app's
    /// bundle identifier, or an app group a sandboxed app shares with its helper.
    public var settingsDomain: String
    /// The folder the Unix socket goes in (`applicationSupport` or `appGroupContainer`).
    public var socketFolder: URL
    /// The localhost HTTP port until the user picks another.
    public var defaultPort: UInt16
    /// Where in the app the server is turned on, for the helper to say: "Settings ▸ General".
    public var settingsLocation: String

    public init(name: String, title: String, helperName: String? = nil, settingsDomain: String, socketFolder: URL,
                defaultPort: UInt16, settingsLocation: String = "Settings") {
        self.name = name
        self.title = title
        self.helperName = helperName ?? name + "-mcp"
        self.settingsDomain = settingsDomain
        self.socketFolder = socketFolder
        self.defaultPort = defaultPort
        self.settingsLocation = settingsLocation
    }

    /// `~/Library/Application Support/<folder>`, for an app that isn't sandboxed.
    public static func applicationSupport(_ folder: String) -> URL {
        URL.homeDirectory.appending(path: "Library/Application Support/\(folder)", directoryHint: .isDirectory)
    }

    /// An app group's container, for a sandboxed app and its helper (both in the group): its path
    /// is short and fixed, so a socket fits there.
    public static func appGroupContainer(_ group: String) -> URL {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)
            ?? URL.homeDirectory.appending(path: "Library/Group Containers/\(group)", directoryHint: .isDirectory)
    }

    /// The title as a possessive, for messages: "Model Primer's", "Signs'".
    public var possessiveTitle: String { title.hasSuffix("s") ? title + "'" : title + "'s" }

    /// Where the Unix socket listens: what `nc -U` would take.
    public var socketPath: String { socketFolder.appending(path: "mcp.sock").path(percentEncoded: false) }

    /// The app's settings: its own defaults in the app (a suite named for one's own bundle isn't
    /// allowed), the app's domain elsewhere (the helper).
    public var defaults: UserDefaults {
        settingsDomain == Bundle.main.bundleIdentifier ? .standard : UserDefaults(suiteName: settingsDomain) ?? .standard
    }

    /// The settings' keys, the same in every app (each has its own domain).
    public enum Key {
        /// Whether the Unix socket is on.
        public static let socket = "assistantServerSocket"
        /// Whether localhost HTTP is on.
        public static let http = "assistantServerHTTP"
        public static let port = "assistantServerPort"
        public static let token = "assistantServerToken"
        /// Before both could be on: one switch and a choice of transport ("unix" or "http").
        static let legacyEnabled = "assistantServerEnabled"
        static let legacyTransport = "assistantServerTransport"
    }

    /// Whether Settings has each transport on.
    public var socketEnabled: Bool { defaults.bool(forKey: Key.socket) }
    public var httpEnabled: Bool { defaults.bool(forKey: Key.http) }

    /// Settings' port, if it's one a user's process may listen on (1024 and up); else the default.
    public var port: UInt16 {
        UInt16(exactly: defaults.integer(forKey: Key.port)).flatMap { $0 >= 1024 ? $0 : nil } ?? defaultPort
    }

    /// The HTTP token as saved, or "" before one is made (`LocalMCPServer.token` makes it).
    public var savedToken: String { defaults.string(forKey: Key.token) ?? "" }

    /// Carries settings from one switch and a transport over to a switch each, once: on with
    /// "http" turns HTTP on, on otherwise the socket. Reads only what was saved, not launch
    /// arguments, so `-assistantServerEnabled YES` for one run isn't saved as a setting.
    func migrateLegacySettings() {
        let defaults = defaults
        guard let saved = defaults.persistentDomain(forName: settingsDomain),
              saved[Key.socket] == nil, saved[Key.http] == nil, let enabled = saved[Key.legacyEnabled] as? Bool else { return }
        let http = (saved[Key.legacyTransport] as? String) == "http"
        defaults.set(enabled && !http, forKey: Key.socket)
        defaults.set(enabled && http, forKey: Key.http)
    }
}
