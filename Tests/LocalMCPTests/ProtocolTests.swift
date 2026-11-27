import Foundation
import Testing
@testable import LocalMCP

/// A session with two tools: one says its `text` back, one throws.
@MainActor
func echoSession() -> MCPSession {
    MCPSession(name: "test", title: "Test", version: "1.0",
               tools: [MCPTool(name: "echo", description: "Says it back", run: { .text($0["text"]?.string ?? "") }),
                       MCPTool(name: "fails", description: "Throws", run: { _ in throw TestProblem("No.") })],
               instructions: "Be kind.")
}

struct TestProblem: LocalizedError {
    var errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

func decode(_ line: String?) throws -> JSONValue {
    try JSONDecoder().decode(JSONValue.self, from: Data(try #require(line).utf8))
}

@Suite("The protocol")
@MainActor
struct ProtocolTests {
    @Test("Initialize, list, and call; notifications get no reply; errors as MCP has them")
    func messages() async throws {
        let s = echoSession()
        let hello = try decode(await s.handle(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"test","version":"1"}}}"#))
        #expect(hello["id"] == .number(1))
        #expect(hello["result"]?["protocolVersion"] == .string("2025-06-18"))
        #expect(hello["result"]?["instructions"] == .string("Be kind."))
        #expect(hello["result"]?["serverInfo"]?["name"] == .string("test"))
        #expect(hello["result"]?["capabilities"]?["tools"] != nil)
        let old = try decode(await s.handle(#"{"jsonrpc":"2.0","id":2,"method":"initialize","params":{"protocolVersion":"2023-01-01"}}"#))
        #expect(old["result"]?["protocolVersion"] == .string(MCPSession.versions[1]))
        #expect(await s.handle(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#) == nil)

        let list = try decode(await s.handle(#"{"jsonrpc":"2.0","id":"a","method":"tools/list"}"#))
        #expect(list["id"] == .string("a"))
        #expect(list["result"]?["tools"]?.array?.compactMap { $0["name"]?.string } == ["echo", "fails"])

        let call = try decode(await s.handle(#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"echo","arguments":{"text":"hi"}}}"#))
        #expect(call["result"]?["content"]?.array?.first?["text"] == .string("hi"))
        #expect(call["result"]?["isError"] == .bool(false))
        let failed = try decode(await s.handle(#"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"fails"}}"#))
        #expect(failed["result"]?["isError"] == .bool(true))
        #expect(failed["result"]?["content"]?.array?.first?["text"] == .string("No."))

        let unknownTool = try decode(await s.handle(#"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"nope"}}"#))
        #expect(unknownTool["error"]?["code"] == .number(-32602))
        let unknown = try decode(await s.handle(#"{"jsonrpc":"2.0","id":6,"method":"resources/list"}"#))
        #expect(unknown["error"]?["code"] == .number(-32601))
        let garbled = try decode(await s.handle("{not json"))
        #expect(garbled["error"]?["code"] == .number(-32700))
    }
}
