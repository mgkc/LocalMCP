import Foundation

// The Model Context Protocol, just enough of it for an AI assistant (Claude Code, Claude Desktop,
// any MCP client) to use an app's tools: JSON-RPC 2.0, one message per line, three methods
// (`initialize`, `tools/list`, `tools/call`) and `ping`. Written here rather than with the MCP
// Swift SDK: that much didn't need a dependency.

/// Any JSON value: what JSON-RPC's messages and a tool's arguments are made of.
public enum JSONValue: Sendable, Equatable, Codable, ExpressibleByStringLiteral, ExpressibleByBooleanLiteral,
    ExpressibleByIntegerLiteral, ExpressibleByFloatLiteral, ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(stringLiteral value: String) { self = .string(value) }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(integerLiteral value: Int) { self = .number(Double(value)) }
    public init(floatLiteral value: Double) { self = .number(value) }
    public init(arrayLiteral elements: JSONValue...) { self = .array(elements) }
    public init(dictionaryLiteral elements: (String, JSONValue)...) {
        self = .object(Dictionary(elements, uniquingKeysWith: { _, last in last }))
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null }
        else if let value = try? container.decode(Bool.self) { self = .bool(value) }
        else if let value = try? container.decode(Double.self) { self = .number(value) }
        else if let value = try? container.decode(String.self) { self = .string(value) }
        else if let value = try? container.decode([JSONValue].self) { self = .array(value) }
        else { self = .object(try container.decode([String: JSONValue].self)) }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case let .bool(value): try container.encode(value)
        case let .number(value):
            // Whole numbers as integers: request ids come back as they went.
            if value == value.rounded(), abs(value) < 1e15 { try container.encode(Int64(value)) } else { try container.encode(value) }
        case let .string(value): try container.encode(value)
        case let .array(value): try container.encode(value)
        case let .object(value): try container.encode(value)
        }
    }

    public subscript(key: String) -> JSONValue? {
        if case let .object(object) = self { object[key] } else { nil }
    }

    public var string: String? { if case let .string(value) = self { value } else { nil } }
    public var number: Double? { if case let .number(value) = self { value } else { nil } }
    public var bool: Bool? { if case let .bool(value) = self { value } else { nil } }
    public var array: [JSONValue]? { if case let .array(value) = self { value } else { nil } }
}

/// What a tool gives back: text (JSON, usually), or an error the assistant reads and can act on
/// (MCP's tool errors are results, not protocol errors).
public struct MCPToolResult: Sendable {
    public var content: [JSONValue]
    public var isError: Bool

    public init(content: [JSONValue], isError: Bool = false) {
        self.content = content
        self.isError = isError
    }

    public static func text(_ text: String) -> MCPToolResult { MCPToolResult(content: [["type": "text", "text": .string(text)]]) }

    public static func error(_ message: String) -> MCPToolResult {
        MCPToolResult(content: [["type": "text", "text": .string(message)]], isError: true)
    }

    /// `value` as compact JSON, keys sorted.
    public static func json(_ value: some Encodable) throws -> MCPToolResult {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return .text(String(decoding: try encoder.encode(value), as: UTF8.self))
    }
}

/// A tool an assistant can call: its name, what it's for (the assistant reads this to decide),
/// its arguments as a JSON Schema, and what it does, on the main actor, where an app's documents are.
public struct MCPTool {
    public var name: String
    public var description: String
    public var inputSchema: JSONValue
    public var run: @MainActor (JSONValue) async throws -> MCPToolResult

    public init(name: String, description: String, inputSchema: JSONValue = ["type": "object", "properties": [:]],
                run: @escaping @MainActor (JSONValue) async throws -> MCPToolResult) {
        self.name = name
        self.description = description
        self.inputSchema = inputSchema
        self.run = run
    }
}

/// One server's conversation with assistants: answers each JSON-RPC line. It keeps nothing
/// between messages, so one session serves every connection, on every transport.
@MainActor
public final class MCPSession {
    /// The protocol versions this answers to; a client asking for another gets the second of these.
    public static let versions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]

    public let name: String
    public let title: String
    public let version: String
    public let tools: [MCPTool]
    /// Told to the assistant once, on `initialize`: what the app is and how to use the tools.
    public let instructions: String

    /// `name` is the server's id ("model-primer"), `title` what people call it ("Model Primer"),
    /// `version` the app's (its bundle's short version by default).
    public init(name: String, title: String, version: String? = nil, tools: [MCPTool], instructions: String) {
        self.name = name
        self.title = title
        self.version = version ?? Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
        self.tools = tools
        self.instructions = instructions
    }

    /// The reply to one line, or `nil` for a notification or a reply to us (there are none).
    public func handle(_ line: String) async -> String? {
        guard let message = try? JSONDecoder().decode(JSONValue.self, from: Data(line.utf8)), case .object = message else {
            return Self.reply(id: .null, error: (-32700, "Parse error"))
        }
        guard let method = message["method"]?.string else { return nil }
        guard let id = message["id"] else { return nil }
        let params = message["params"] ?? [:]
        switch method {
        case "initialize":
            let asked = params["protocolVersion"]?.string ?? ""
            let version = Self.versions.contains(asked) ? asked : Self.versions[1]
            return Self.reply(id: id, result: [
                "protocolVersion": .string(version),
                "capabilities": ["tools": [:]],
                "serverInfo": ["name": .string(name), "title": .string(title), "version": .string(self.version)],
                "instructions": .string(instructions),
            ])
        case "ping":
            return Self.reply(id: id, result: [:])
        case "tools/list":
            return Self.reply(id: id, result: ["tools": .array(tools.map {
                ["name": .string($0.name), "description": .string($0.description), "inputSchema": $0.inputSchema]
            })])
        case "tools/call":
            guard let name = params["name"]?.string, let tool = tools.first(where: { $0.name == name }) else {
                return Self.reply(id: id, error: (-32602, "Unknown tool: \(params["name"]?.string ?? "none")"))
            }
            let result: MCPToolResult
            do { result = try await tool.run(params["arguments"] ?? [:]) } catch {
                result = .error(error.localizedDescription)
            }
            return Self.reply(id: id, result: ["content": .array(result.content), "isError": .bool(result.isError)])
        default:
            return Self.reply(id: id, error: (-32601, "Method not found: \(method)"))
        }
    }

    private static func reply(id: JSONValue, result: JSONValue) -> String {
        line(["jsonrpc": "2.0", "id": id, "result": result])
    }

    private static func reply(id: JSONValue, error: (code: Int, message: String)) -> String {
        line(["jsonrpc": "2.0", "id": id, "error": ["code": .number(Double(error.code)), "message": .string(error.message)]])
    }

    private static func line(_ message: JSONValue) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        // No newlines inside: a message is a line.
        return (try? String(decoding: encoder.encode(message), as: UTF8.self)) ?? #"{"jsonrpc":"2.0","id":null,"error":{"code":-32603,"message":"Internal error"}}"#
    }
}
