import AppKit
import Foundation

// An MCP Bundle (.mcpb) for Claude Desktop: a zip with manifest.json at its root, which Claude
// Desktop installs on a double-click. The server it names is the app's helper, by absolute path,
// so the bundle is small and the helper stays the copy signed with the app; export again if the
// app moves. The helper reads the transports, port, and token from the app's settings, so the
// bundle asks the user for nothing.
// Format: https://github.com/modelcontextprotocol/mcpb/blob/main/MANIFEST.md (manifest 0.3).

public struct ClaudeDesktopBundle: Sendable {
    public struct Failure: LocalizedError {
        public var errorDescription: String?
        public init(_ message: String) { errorDescription = message }
    }

    /// The bundle's entry point: a launcher for the helper, for clients that run `entry_point` rather than `mcp_config`.
    public static let entryPoint = "server/helper"

    public struct Manifest: Encodable, Equatable {
        public struct Author: Encodable, Equatable {
            public var name: String
            public var url: String?
        }
        public struct Server: Encodable, Equatable {
            public struct Configuration: Encodable, Equatable {
                public var command: String
                public var args: [String]
            }
            public var type = "binary"
            public var entryPoint: String
            public var mcpConfig: Configuration

            enum CodingKeys: String, CodingKey {
                case type
                case entryPoint = "entry_point"
                case mcpConfig = "mcp_config"
            }
        }
        public struct Tool: Encodable, Equatable {
            public var name: String
            public var description: String
        }
        public struct Compatibility: Encodable, Equatable {
            public var platforms: [String]
        }

        public var manifestVersion = "0.3"
        public var name: String
        public var displayName: String
        public var version: String
        public var description: String
        public var longDescription: String
        public var author: Author
        public var icon: String?
        public var server: Server
        public var tools: [Tool]
        public var compatibility = Compatibility(platforms: ["darwin"])

        enum CodingKeys: String, CodingKey {
            case manifestVersion = "manifest_version"
            case name
            case displayName = "display_name"
            case version, description
            case longDescription = "long_description"
            case author, icon, server, tools, compatibility
        }
    }

    public var configuration: LocalMCPConfiguration
    /// One line, then a paragraph: what the assistant can do with the app.
    public var description: String
    public var longDescription: String
    public var author: String
    /// The tools' names and descriptions, for Claude Desktop to list.
    public var tools: [(name: String, description: String)]

    public init(configuration: LocalMCPConfiguration, description: String, longDescription: String, author: String,
                tools: [(name: String, description: String)]) {
        self.configuration = configuration
        self.description = description
        self.longDescription = longDescription
        self.author = author
        self.tools = tools
    }

    /// The tools of a session's kind, for `tools`.
    @MainActor
    public static func listing(_ tools: [MCPTool]) -> [(name: String, description: String)] {
        tools.map { ($0.name, $0.description) }
    }

    /// The manifest for a helper at `helperPath`.
    public func manifest(helperPath: String, appVersion: String, includesIcon: Bool) -> Manifest {
        Manifest(name: configuration.name, displayName: configuration.title, version: Self.semanticVersion(appVersion),
                 description: description, longDescription: longDescription, author: .init(name: author),
                 icon: includesIcon ? "icon.png" : nil,
                 server: .init(entryPoint: Self.entryPoint, mcpConfig: .init(command: helperPath, args: [])),
                 tools: tools.map { Manifest.Tool(name: $0.name, description: $0.description) })
    }

    /// Writes the bundle's files into `folder`: manifest, launcher, and icon if there is one.
    public func writeContents(to folder: URL, helperPath: String, appVersion: String, icon: NSImage?) throws {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: folder.appending(path: "server"), withIntermediateDirectories: true)
        let iconData = icon.flatMap(Self.pngData)
        if let iconData { try iconData.write(to: folder.appending(path: "icon.png")) }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(manifest(helperPath: helperPath, appVersion: appVersion, includesIcon: iconData != nil))
            .write(to: folder.appending(path: "manifest.json"))

        let launcher = folder.appending(path: Self.entryPoint)
        try Data("#!/bin/sh\nexec \(Self.shellQuoted(helperPath)) \"$@\"\n".utf8).write(to: launcher)
        try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: launcher.path(percentEncoded: false))
    }

    /// Builds `<title>.mcpb` for the helper at `helperPath` in a fresh temporary folder and returns its URL.
    @MainActor
    public func build(helperPath: String) throws -> URL {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
        let work = FileManager.default.temporaryDirectory.appending(path: "mcpb-\(UUID().uuidString)")
        let contents = work.appending(path: "contents")
        try writeContents(to: contents, helperPath: helperPath, appVersion: version, icon: NSApp?.applicationIconImage)
        let bundle = work.appending(path: "\(configuration.title).mcpb")
        try Self.zip(contents, to: bundle)
        return bundle
    }

    /// Opens the bundle in its handler, Claude Desktop if it's installed, which offers to install it.
    @MainActor
    public func openInClaudeDesktop(helperPath: String) throws {
        let bundle = try build(helperPath: helperPath)
        guard NSWorkspace.shared.urlForApplication(toOpen: bundle) != nil else {
            throw Failure("No app here opens .mcpb files. Install Claude Desktop, or save the bundle and open it there.")
        }
        NSWorkspace.shared.open(bundle)
    }

    /// Asks where to save the bundle, then copies it there.
    @MainActor
    public func save(helperPath: String) throws {
        let bundle = try build(helperPath: helperPath)
        let panel = NSSavePanel()
        panel.nameFieldStringValue = bundle.lastPathComponent
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        if FileManager.default.fileExists(atPath: destination.path(percentEncoded: false)) {
            try FileManager.default.removeItem(at: destination)
        }
        try FileManager.default.copyItem(at: bundle, to: destination)
    }

    /// Zips the folder's contents, not the folder, so manifest.json is at the archive's root.
    /// `ditto` keeps the launcher's executable bit, which Foundation's zipping doesn't promise.
    public static func zip(_ folder: URL, to archive: URL) throws {
        let ditto = Process()
        ditto.executableURL = URL(filePath: "/usr/bin/ditto")
        ditto.arguments = ["-c", "-k", "--norsrc", "--noextattr", folder.path(percentEncoded: false), archive.path(percentEncoded: false)]
        try ditto.run()
        ditto.waitUntilExit()
        guard ditto.terminationStatus == 0 else { throw Failure("Couldn't zip the bundle (ditto exited \(ditto.terminationStatus)).") }
    }

    /// Bundle versions are semver: "1.0" becomes "1.0.0".
    public static func semanticVersion(_ version: String) -> String {
        var parts = version.split(separator: ".").map(String.init).filter { Int($0) != nil }
        while parts.count < 3 { parts.append("0") }
        return parts.prefix(3).joined(separator: ".")
    }

    private static func shellQuoted(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func pngData(_ image: NSImage) -> Data? {
        let size = NSSize(width: 256, height: 256)
        guard let representation = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height), bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: representation)
        image.draw(in: NSRect(origin: .zero, size: size))
        NSGraphicsContext.restoreGraphicsState()
        return representation.representation(using: .png, properties: [:])
    }
}
