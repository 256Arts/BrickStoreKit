#if os(macOS)
import Foundation

/// Which groups of tools the MCP server offers (BrickStore's `Config::McpPermission`).
public struct MCPPermissions: OptionSet, Hashable, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    /// `catalog_query`, `catalog_schema`, `catalog_price_guide`, `catalog_picture`.
    public static let catalogRead = MCPPermissions(rawValue: 0x01)
    /// `document_list`, `document_read`.
    public static let documentRead = MCPPermissions(rawValue: 0x02)
    /// `document_create`, `document_open`, `document_import_*`.
    public static let documentOpen = MCPPermissions(rawValue: 0x04)
    /// `document_add_lots`, `document_edit_lots`, `document_remove_lots`.
    public static let documentEdit = MCPPermissions(rawValue: 0x08)
    /// `document_save`, `document_export_bl_xml`.
    public static let documentSave = MCPPermissions(rawValue: 0x10)

    public static let all: MCPPermissions = [.catalogRead, .documentRead, .documentOpen, .documentEdit, .documentSave]
}

/// What a tool call returns: MCP content blocks, flagged as an error or not.
public struct MCPToolResult: Hashable, Sendable {
    public var content: [JSONValue]
    public var isError: Bool

    public static func text(_ text: String, isError: Bool = false) -> MCPToolResult {
        MCPToolResult(content: [["type": "text", "text": .string(text)]], isError: isError)
    }

    public static func error(_ message: String) -> MCPToolResult { .text(message, isError: true) }

    /// A JSON response, as compact text (what BrickStore's tools return).
    public static func json(_ value: JSONValue) -> MCPToolResult { .text(value.jsonString) }

    public static func image(_ data: Data, mimeType: String, caption: String?) -> MCPToolResult {
        var content: [JSONValue] = []
        if let caption { content.append(["type": "text", "text": .string(caption)]) }
        content.append(["type": "image", "data": .string(data.base64EncodedString()), "mimeType": .string(mimeType)])
        return MCPToolResult(content: content, isError: false)
    }
}

/// The Model Context Protocol endpoint: JSON-RPC 2.0 over whatever transport hands it messages
/// (`MCPHTTPServer`). Ports BrickStore's `McpServer` dispatch (`initialize`, `ping`, `tools/list`,
/// `tools/call`); the tools (`MCPTools.swift`) call `WorkspaceActions` only.
@MainActor
public final class MCPServer {
    /// Newest first; `initialize` echoes the client's version when it's one of these.
    public static let protocolVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
    public static let serverName = "BrickStore MCP Server"

    public let actions: WorkspaceActions
    /// Tools outside these permissions are neither listed nor callable.
    public var permissions: MCPPermissions
    let tools: [MCPTool]

    public init(workspace: Workspace, permissions: MCPPermissions = .all) {
        actions = workspace.actions
        self.permissions = permissions
        tools = MCPTool.all
    }

    var availableTools: [MCPTool] { tools.filter { permissions.contains($0.permission) } }

    /// Handles one HTTP body: a JSON-RPC message or a batch. Returns the response body, or `nil`
    /// when there's nothing to answer (only notifications or responses).
    public func handle(_ body: Data) async -> Data? {
        guard let message = try? JSONValue(data: body) else {
            return Self.error(id: .null, code: -32700, message: "Parse error: the body isn't valid JSON").data()
        }
        return await handle(message)?.data()
    }

    public func handle(_ message: JSONValue) async -> JSONValue? {
        guard case let .array(batch) = message else { return await handleSingle(message) }
        guard !batch.isEmpty else { return Self.error(id: .null, code: -32600, message: "Invalid Request: empty batch") }
        var responses: [JSONValue] = []
        for message in batch {
            if let response = await handleSingle(message) { responses.append(response) }
        }
        return responses.isEmpty ? nil : .array(responses)
    }

    func handleSingle(_ message: JSONValue) async -> JSONValue? {
        guard case let .object(rpc) = message else {
            return Self.error(id: .null, code: -32600, message: "Invalid Request: expected a JSON-RPC object")
        }
        let id = rpc["id"]
        guard let method = rpc["method"]?.stringValue else {
            // A response to a server request (we send none) or garbage.
            if rpc["result"] != nil || rpc["error"] != nil { return nil }
            return Self.error(id: id ?? .null, code: -32600, message: "Invalid Request: no method")
        }
        let params = rpc["params"]?.objectValue ?? [:]
        guard let id else { return nil } // notifications (notifications/initialized, cancelled…) need no answer

        switch method {
        case "initialize":
            return Self.success(id: id, result: initializeResult(params))
        case "ping":
            return Self.success(id: id, result: [:])
        case "tools/list":
            return Self.success(id: id, result: ["tools": .array(availableTools.map(\.listing))])
        case "tools/call":
            guard let name = params["name"]?.stringValue else {
                return Self.error(id: id, code: -32602, message: "Invalid params: no tool name")
            }
            guard let tool = availableTools.first(where: { $0.name == name }) else {
                let enabled = tools.contains { $0.name == name }
                return Self.error(id: id, code: -32602, message: enabled
                    ? "Tool \(name) is turned off in BrickStore’s settings"
                    : "Unknown tool: \(name)")
            }
            let arguments = MCPArguments(params["arguments"]?.objectValue ?? [:])
            let result = await tool.call(arguments, actions)
            return Self.success(id: id, result: ["content": .array(result.content), "isError": .bool(result.isError)])
        default:
            return Self.error(id: id, code: -32601, message: "Method not found: \(method)")
        }
    }

    func initializeResult(_ params: [String: JSONValue]) -> JSONValue {
        let requested = params["protocolVersion"]?.stringValue ?? ""
        let version = Self.protocolVersions.contains(requested) ? requested : Self.protocolVersions[0]
        let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
        return [
            "protocolVersion": .string(version),
            "capabilities": ["tools": [:]],
            "serverInfo": ["name": .string(Self.serverName), "version": .string(appVersion)],
            "instructions": """
                BrickStore manages LEGO inventories for BrickLink. Use catalog_query/catalog_schema to find items, \
                document_list to find inventories (address them by their "id"), and document_read before editing lots \
                by row. Edits are undoable in BrickStore and save automatically.
                """,
        ]
    }

    static func success(id: JSONValue, result: JSONValue) -> JSONValue {
        ["jsonrpc": "2.0", "id": id, "result": result]
    }

    static func error(id: JSONValue, code: Int, message: String) -> JSONValue {
        ["jsonrpc": "2.0", "id": id, "error": ["code": .int(code), "message": .string(message)]]
    }
}
#endif
