import AppKit
import Foundation
import Testing
@testable import LocalMCP

@Suite("Claude Desktop bundle")
@MainActor
struct BundleTests {
    private let helper = "/Applications/Test.app/Contents/Helpers/test-mcp.app/Contents/MacOS/test-mcp"

    private var bundle: ClaudeDesktopBundle {
        ClaudeDesktopBundle(configuration: Scratch().configuration, description: "One line.", longDescription: "A paragraph.",
                            author: "Someone", tools: ClaudeDesktopBundle.listing(echoSession().tools))
    }

    @Test("Versions become semver")
    func versions() {
        #expect(ClaudeDesktopBundle.semanticVersion("1.0") == "1.0.0")
        #expect(ClaudeDesktopBundle.semanticVersion("2") == "2.0.0")
        #expect(ClaudeDesktopBundle.semanticVersion("1.2.3.4") == "1.2.3")
    }

    @Test("The manifest names the helper and the tools")
    func manifest() throws {
        let json = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(bundle.manifest(helperPath: helper, appVersion: "1.0", includesIcon: true)))
        #expect(json["manifest_version"] == "0.3")
        #expect(json["name"] == "test")
        #expect(json["display_name"] == "Test")
        #expect(json["version"] == "1.0.0")
        #expect(json["server"]?["type"] == "binary")
        #expect(json["server"]?["entry_point"] == .string(ClaudeDesktopBundle.entryPoint))
        #expect(json["server"]?["mcp_config"]?["command"] == .string(helper))
        #expect(json["compatibility"]?["platforms"] == ["darwin"])
        #expect(json["tools"]?.array?.compactMap { $0["name"]?.string } == ["echo", "fails"])
        #expect(json["icon"] == "icon.png")
    }

    @Test("The archive has the manifest at its root and an executable launcher")
    func archive() throws {
        let work = FileManager.default.temporaryDirectory.appending(path: "mcpb-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: work) }
        let contents = work.appending(path: "contents")
        try bundle.writeContents(to: contents, helperPath: helper, appVersion: "1.0",
                                 icon: NSImage(size: NSSize(width: 16, height: 16), flipped: false) { _ in true })
        let launcher = contents.appending(path: ClaudeDesktopBundle.entryPoint).path(percentEncoded: false)
        #expect(FileManager.default.isExecutableFile(atPath: launcher))
        #expect(try String(contentsOfFile: launcher, encoding: .utf8).contains("exec '\(helper)' \"$@\""))
        let archive = work.appending(path: "Test.mcpb")
        try ClaudeDesktopBundle.zip(contents, to: archive)
        let names = Set(entryNames(in: try Data(contentsOf: archive)))
        #expect(names.isSuperset(of: ["manifest.json", ClaudeDesktopBundle.entryPoint, "icon.png"]))
        #expect(!names.contains { $0.hasPrefix("contents/") }, "the folder itself isn't in the archive")
    }

    /// File names from a zip's central directory.
    private func entryNames(in data: Data) -> [String] {
        let bytes = [UInt8](data)
        var names: [String] = []
        var i = 0
        while i + 46 < bytes.count {
            if bytes[i] == 0x50, bytes[i + 1] == 0x4b, bytes[i + 2] == 0x01, bytes[i + 3] == 0x02 {
                let length = Int(bytes[i + 28]) | Int(bytes[i + 29]) << 8
                names.append(String(decoding: bytes[(i + 46)..<(i + 46 + length)], as: UTF8.self))
                i += 46 + length
            } else {
                i += 1
            }
        }
        return names
    }
}
