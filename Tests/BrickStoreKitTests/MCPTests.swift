import Foundation
import Testing
@testable import BrickCore
@testable import BrickInventoryTools
@testable import BrickStoreKit

@MainActor @Suite struct MCPJSONRPCTests {
    func server(_ permissions: MCPPermissions = .all) throws -> (MCPServer, TemporaryFolder) {
        let folder = try TemporaryFolder()
        return (MCPServer(workspace: makeOfflineWorkspace(folder), permissions: permissions), folder)
    }

    func call(_ server: MCPServer, _ json: String) async throws -> JSONValue? {
        try await server.handle(Data(json.utf8)).map { try JSONValue(data: $0) }
    }

    @Test func initializeNegotiatesTheVersion() async throws {
        let (server, _) = try server()
        let response = try #require(try await call(server, #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05"}}"#))
        #expect(response["id"] == 1 && response["jsonrpc"] == "2.0")
        #expect(response["result"]?["protocolVersion"] == "2024-11-05")
        #expect(response["result"]?["serverInfo"]?["name"] == "BrickStore MCP Server")
        #expect(response["result"]?["capabilities"]?["tools"] == [:])

        let future = try await call(server, #"{"jsonrpc":"2.0","id":"a","method":"initialize","params":{"protocolVersion":"2099-01-01"}}"#)
        #expect(future?["id"] == "a")
        #expect(future?["result"]?["protocolVersion"] == .string(MCPServer.protocolVersions[0]))
    }

    @Test func notificationsAndErrors() async throws {
        let (server, _) = try server()
        #expect(try await call(server, #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#) == nil)
        #expect(try await call(server, #"{"jsonrpc":"2.0","method":"initialized"}"#) == nil)
        #expect(try await call(server, #"{"jsonrpc":"2.0","id":5,"result":{}}"#) == nil)
        #expect(try await call(server, #"{"jsonrpc":"2.0","id":2,"method":"ping"}"#)?["result"] == [:])

        let missing = try await call(server, #"{"jsonrpc":"2.0","id":3,"method":"resources/list"}"#)
        #expect(missing?["error"]?["code"] == -32601 && missing?["id"] == 3)
        #expect(try await call(server, "{not json")?["error"]?["code"] == -32700)
        #expect(try await call(server, "42")?["error"]?["code"] == -32600)
        #expect(try await call(server, "[]")?["error"]?["code"] == -32600)
        #expect(try await call(server, #"{"jsonrpc":"2.0","id":4}"#)?["error"]?["code"] == -32600)
    }

    @Test func batches() async throws {
        let (server, _) = try server()
        let response = try await call(server, #"[{"jsonrpc":"2.0","id":1,"method":"ping"},{"jsonrpc":"2.0","method":"notifications/initialized"},{"jsonrpc":"2.0","id":2,"method":"nope"}]"#)
        let items = try #require(response?.arrayValue)
        #expect(items.count == 2)
        #expect(items[0]["id"] == 1 && items[1]["error"]?["code"] == -32601)
        #expect(try await call(server, #"[{"jsonrpc":"2.0","method":"notifications/initialized"}]"#) == nil)
    }

    @Test func toolsMatchBrickStore() async throws {
        let (server, _) = try server()
        let response = try await call(server, #"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#)
        let tools = try #require(response?["result"]?["tools"]?.arrayValue)
        let names = Set(tools.compactMap { $0["name"]?.stringValue })
        #expect(names == [
            "catalog_query", "catalog_schema", "catalog_price_guide", "catalog_picture",
            "document_list", "document_read", "document_create", "document_open", "document_import_bl_xml",
            "document_import_part_inventory", "document_add_lots", "document_edit_lots", "document_remove_lots",
            "document_save", "document_export_bl_xml",
        ])
        for tool in tools {
            #expect(tool["inputSchema"]?["type"] == "object", "\(tool["name"] ?? nil)")
            #expect(tool["description"]?.stringValue?.isEmpty == false)
        }
        let edit = try #require(tools.first { $0["name"] == "document_edit_lots" })
        #expect(edit["inputSchema"]?["required"] == ["edits"])
        #expect(edit["inputSchema"]?["properties"]?["edits"]?["items"]?["properties"]?["sub_condition"]?["enum"]
            == ["none", "complete", "incomplete", "sealed"])
        #expect(tools.first { $0["name"] == "document_remove_lots" }?["annotations"]?["destructiveHint"] == true)
    }

    @Test func permissionsLimitTools() async throws {
        let (server, _) = try server([.catalogRead, .documentRead])
        let response = try await call(server, #"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#)
        let names = try #require(response?["result"]?["tools"]?.arrayValue).compactMap { $0["name"]?.stringValue }
        #expect(names == ["catalog_query", "catalog_schema", "catalog_price_guide", "catalog_picture", "document_list", "document_read"])

        let off = try await call(server, #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"document_remove_lots","arguments":{}}}"#)
        #expect(off?["error"]?["code"] == -32602)
        #expect(off?["error"]?["message"]?.stringValue?.contains("turned off") == true)
        let unknown = try await call(server, #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"rm_rf"}}"#)
        #expect(unknown?["error"]?["message"] == "Unknown tool: rm_rf")
    }
}

@MainActor @Suite struct MCPToolTests {
    struct Fixture {
        let folder: TemporaryFolder
        let workspace: Workspace
        let server: MCPServer
        let id: InventoryID
    }

    func makeFixture() async throws -> Fixture {
        let folder = try TemporaryFolder()
        let workspace = makeOfflineWorkspace(folder)
        await workspace.library.start()
        let item = try await workspace.library.create(named: "Fixture", data: fixture("imported.bsx"))
        workspace.document(for: item.id)?.autosaveDelay = nil
        return Fixture(folder: folder, workspace: workspace, server: MCPServer(workspace: workspace), id: item.id)
    }

    /// Calls a tool; returns its parsed JSON text (or the error text as a string) and whether it failed.
    func call(_ server: MCPServer, _ name: String, _ arguments: JSONValue = [:]) async throws -> (JSONValue, isError: Bool) {
        let request: JSONValue = ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": .string(name), "arguments": arguments]]
        let response = try #require(await server.handle(request))
        let result = try #require(response["result"])
        let text = try #require(result["content"]?.arrayValue?.first?["text"]?.stringValue)
        let isError = result["isError"] == true
        return (isError ? .string(text) : try JSONValue(data: Data(text.utf8)), isError)
    }

    @Test func listAndRead() async throws {
        let f = try await makeFixture()
        let (list, failed) = try await call(f.server, "document_list")
        #expect(!failed)
        #expect(list["count"] == 1)
        let entry = try #require(list["documents"]?.arrayValue?.first)
        #expect(entry["id"] == "library:Fixture.bsx" && entry["index"] == 0 && entry["kind"] == "library")

        let (page, _) = try await call(f.server, "document_read", ["id": "library:Fixture.bsx", "offset": 1, "limit": 2])
        let lots = try #require(f.workspace.document(for: f.id)?.inventory.lots)
        try #require(lots.count > 3)
        #expect(page["lots"]?.arrayValue?.map { $0["row"] } == [1, 2])
        #expect(page["lots"]?.arrayValue?.first?["item_id"] == .string(lots[1].itemID))
        #expect(page["document"]?["lot_count"] == .int(lots.count))
        #expect(page["note"]?.stringValue?.contains("offset 3") == true)

        // BrickStore's `index` still works, and so does a title.
        let (byIndex, _) = try await call(f.server, "document_read", ["index": 0, "limit": "1"])
        #expect(byIndex["lots"]?.arrayValue?.count == 1)
        let (byTitle, _) = try await call(f.server, "document_read", ["id": "fixture", "limit": 1])
        #expect(byTitle["document"]?["id"] == "library:Fixture.bsx")

        let (missing, missingFailed) = try await call(f.server, "document_read", ["index": 7])
        #expect(missingFailed && missing.stringValue?.contains("document_list") == true)
        let (none, noneFailed) = try await call(f.server, "document_read")
        #expect(noneFailed && none.stringValue?.contains("No inventory") == true)
    }

    @Test func editAndRemove() async throws {
        let f = try await makeFixture()
        let document = try #require(f.workspace.document(for: f.id))
        _ = try await call(f.server, "document_read", ["id": "library:Fixture.bsx"])
        let count = document.inventory.lots.count

        let (bad, badFailed) = try await call(f.server, "document_edit_lots", ["id": "library:Fixture.bsx", "edits": [["row": 0, "status": "maybe"]]])
        #expect(badFailed && bad == "Invalid status: use include, exclude or extra")
        let (wrongType, wrongTypeFailed) = try await call(f.server, "document_edit_lots", ["id": "library:Fixture.bsx", "edits": [["row": 0, "quantity": "lots"]]])
        #expect(wrongTypeFailed && wrongType == "quantity must be an integer")
        #expect(!document.canUndo)

        let (edited, failed) = try await call(f.server, "document_edit_lots", ["id": "library:Fixture.bsx", "edits": [
            ["row": 1, "quantity": 12, "condition": "used", "remarks": "Bin 3", "stockroom": "b", "price": 0.25],
        ]])
        #expect(!failed)
        let lot = try #require(edited["edited_lots"]?.arrayValue?.first)
        #expect(lot["row"] == 1 && lot["quantity"] == 12 && lot["condition"] == "used" && lot["remarks"] == "Bin 3")
        #expect(lot["stockroom"] == "B" && lot["price"] == 0.25)
        #expect(edited["document"]?["modified"] == true)
        #expect(document.inventory.lots[1].quantity == 12 && document.canUndo)

        let (removed, _) = try await call(f.server, "document_remove_lots", ["id": "library:Fixture.bsx", "rows": [0, 1]])
        #expect(removed["removed_lots"]?.arrayValue?.map { $0["row"] } == [0, 1])
        #expect(document.inventory.lots.count == count - 2)
        let (dup, dupFailed) = try await call(f.server, "document_remove_lots", ["id": "library:Fixture.bsx", "rows": [0, 0]])
        #expect(dupFailed && dup.stringValue?.contains("more than once") == true)
    }

    @Test func createAndExport() async throws {
        let f = try await makeFixture()
        let (created, failed) = try await call(f.server, "document_create", ["name": "From AI", "currency_code": "EUR"])
        #expect(!failed && created["document"]?["id"] == "library:From AI.bsx")

        let (export, _) = try await call(f.server, "document_export_bl_xml", ["id": "library:Fixture.bsx", "rows": [0]])
        #expect(export["exported_lots"]?.intValue ?? 0 <= 1)
        #expect(export["xml"]?.stringValue?.contains("INVENTORY") == true)
        #expect(export["file_path"] == nil)

        let path = f.folder.url.appending(path: "Export").path(percentEncoded: false)
        let (written, _) = try await call(f.server, "document_export_bl_xml", ["id": "library:Fixture.bsx", "file_path": .string(path)])
        #expect(written["file_path"] == .string(path + ".xml"))
        #expect(FileManager.default.fileExists(atPath: path + ".xml"))

        let (relative, relativeFailed) = try await call(f.server, "document_open", ["file_path": "Parts.bsx"])
        #expect(relativeFailed && relative == "file_path must be an absolute path")
    }

    @Test func lotArguments() throws {
        let args = MCPArguments(["color": 5, "status": "EXTRA", "quantity": "3", "price": 1, "retain": "true", "comments": ""])
        let changes = try args.lotChanges()
        #expect(changes == LotChanges(color: .id(5), status: .extra, quantity: 3, price: 1, comments: "", retain: true))
        #expect(try MCPArguments(["color": " Red "]).color() == .name("Red"))
        #expect(try MCPArguments(["color": .null]).color() == nil)
        #expect(throws: MCPArgumentError(message: "retain must be true or false")) { try MCPArguments(["retain": 1]).lotChanges() }
        #expect(throws: MCPArgumentError(message: "Invalid stockroom: use none, A, B or C")) { try MCPArguments(["stockroom": "D"]).lotChanges() }
    }
}

@Suite struct MCPHTTPTests {
    @Test func parsesRequests() throws {
        let raw = "POST /message?sessionId=abc HTTP/1.1\r\nHost: localhost:45111\r\nContent-Type: application/json\r\nContent-Length: 4\r\n\r\n{}{}GET / HTTP/1.1\r\n\r\n"
        guard case let .request(request, consumed) = HTTPParser.parse(Data(raw.utf8)) else { Issue.record("not parsed"); return }
        #expect(request.method == "POST" && request.path == "/message" && request.queryItems["sessionId"] == "abc")
        #expect(request.headers["content-type"] == "application/json" && request.body == Data("{}{}".utf8))
        #expect(request.keepsAlive)
        // Pipelined requests stay in the buffer.
        let rest = Data(raw.utf8).dropFirst(consumed)
        guard case let .request(next, _) = HTTPParser.parse(Data(rest)) else { Issue.record("second not parsed"); return }
        #expect(next.method == "GET" && next.body.isEmpty)
    }

    @Test func incompleteAndInvalid() {
        #expect(HTTPParser.parse(Data("POST / HTTP/1.1\r\nContent-Le".utf8)) == .incomplete(expectsContinue: false))
        #expect(HTTPParser.parse(Data("POST / HTTP/1.1\r\nContent-Length: 10\r\n\r\n{}".utf8)) == .incomplete(expectsContinue: false))
        #expect(HTTPParser.parse(Data("POST / HTTP/1.1\r\nExpect: 100-continue\r\nContent-Length: 10\r\n\r\n".utf8)) == .incomplete(expectsContinue: true))
        #expect(HTTPParser.parse(Data("POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n".utf8)) == .invalid(411))
        #expect(HTTPParser.parse(Data("POST / HTTP/1.1\r\nContent-Length: -1\r\n\r\n".utf8)) == .invalid(400))
        #expect(HTTPParser.parse(Data("garbage\r\n\r\n".utf8)) == .invalid(400))
        #expect(HTTPParser.parse(Data(repeating: 65, count: HTTPParser.maxHeaderSize + 1)) == .invalid(431))
        guard case let .request(old, _) = HTTPParser.parse(Data("GET / HTTP/1.0\r\n\r\n".utf8)) else { return }
        #expect(!old.keepsAlive)
    }

    @Test func refusesOtherOrigins() {
        func request(_ headers: [String: String]) -> HTTPRequest {
            HTTPRequest(method: "POST", target: "/", version: "HTTP/1.1", headers: headers, body: Data())
        }
        #expect(LoopbackCheck.allows(request([:])))
        #expect(LoopbackCheck.allows(request(["host": "localhost:45111"])))
        #expect(LoopbackCheck.allows(request(["host": "127.0.0.1:45111", "origin": "http://localhost:3000"])))
        #expect(LoopbackCheck.allows(request(["host": "[::1]:45111"])))
        #expect(!LoopbackCheck.allows(request(["host": "evil.example:45111"])))
        #expect(!LoopbackCheck.allows(request(["host": "localhost:45111", "origin": "https://evil.example"])))
        #expect(!LoopbackCheck.allows(request(["host": "localhost:45111", "origin": "null"])))
        #expect(!LoopbackCheck.allows(request(["host": "192.168.1.5:45111"])))
    }

    /// A real listener on a free port: Streamable HTTP, the legacy SSE transport, and refusals.
    @Test(.timeLimit(.minutes(1))) func serves() async throws {
        let server = MCPHTTPServer { body in
            let message = try? JSONValue(data: body)
            guard let id = message?["id"] else { return nil }
            return (["jsonrpc": "2.0", "id": id, "result": ["echo": message?["method"] ?? nil]] as JSONValue).data()
        }
        let (ports, portContinuation) = AsyncStream.makeStream(of: UInt16.self)
        let task = Task { try await server.run(port: 0) { portContinuation.yield($0) } }
        defer { task.cancel() }
        var portIterator = ports.makeAsyncIterator()
        let port = try #require(await portIterator.next())
        let base = try #require(URL(string: "http://localhost:\(port)"))
        let session = URLSession(configuration: .ephemeral)

        func post(_ path: String, _ body: String, headers: [String: String] = [:]) async throws -> (Data, Int) {
            var request = URLRequest(url: URL(string: path, relativeTo: base)!)
            request.httpMethod = "POST"
            request.httpBody = Data(body.utf8)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
            let (data, response) = try await session.data(for: request)
            return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
        }

        let (data, status) = try await post("/", #"{"jsonrpc":"2.0","id":7,"method":"ping"}"#)
        #expect(status == 200)
        #expect(try JSONValue(data: data)["result"]?["echo"] == "ping")
        #expect(try await post("/mcp", #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#).1 == 202)
        #expect(try await post("/", "{}", headers: ["Origin": "https://evil.example"]).1 == 403)
        #expect(try await post("/nope", "{}").1 == 404)
        #expect(try await post("/message?sessionId=nope", "{}").1 == 404)
        let (_, getResponse) = try await session.data(from: base)
        #expect((getResponse as? HTTPURLResponse)?.statusCode == 405)

        // Legacy HTTP+SSE: the endpoint event, then responses as message events.
        let (bytes, sseResponse) = try await session.bytes(from: base.appending(path: "sse"))
        #expect((sseResponse as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type") == "text/event-stream")
        var iterator = bytes.lines.makeAsyncIterator()
        func nextLine() async throws -> String? {
            while let line = try await iterator.next() { if !line.isEmpty { return line } }
            return nil
        }
        #expect(try await nextLine() == "event: endpoint")
        let endpoint = try #require(try await nextLine()?.replacing("data: ", with: ""))
        #expect(endpoint.hasPrefix("/message?sessionId="))
        #expect(await server.sessions.count == 1)
        let (_, accepted) = try await post(endpoint, #"{"jsonrpc":"2.0","id":"s1","method":"tools/list"}"#)
        #expect(accepted == 202)
        #expect(try await nextLine() == "event: message")
        let message = try #require(try await nextLine()?.replacing("data: ", with: ""))
        let json = try JSONValue(data: Data(message.utf8))
        #expect(json["id"] == "s1" && json["result"]?["echo"] == "tools/list")
    }
}

@MainActor @Suite struct MCPServiceTests {
    func waitFor(_ service: MCPService, _ done: (MCPService.State) -> Bool) async throws {
        for _ in 0 ..< 200 where !done(service.state) { try await Task.sleep(for: .milliseconds(25)) }
    }

    @Test(.timeLimit(.minutes(1))) func startsStopsAndReportsBusyPorts() async throws {
        let folder = try TemporaryFolder()
        let workspace = makeOfflineWorkspace(folder)
        let service = MCPService(workspace: workspace)
        service.start(port: 0, permissions: [.catalogRead])
        try await waitFor(service) { if case .running = $0 { true } else { false } }
        guard case let .running(port) = service.state else { Issue.record("not running: \(service.state)"); return }
        #expect(service.url?.absoluteString == "http://localhost:\(port)/")
        #expect(service.permissions == [.catalogRead])

        let other = MCPService(workspace: workspace)
        other.start(port: port, permissions: .all)
        try await waitFor(other) { if case .failed = $0 { true } else { false } }
        #expect(other.state == .failed("Port \(port) is used by another app."))

        service.stop()
        #expect(service.state == .stopped)
        // The port is free again once the listener has wound down.
        other.start(port: port, permissions: .all)
        try await waitFor(other) { $0 == .running(port: port) }
        #expect(other.state == .running(port: port))
        other.stop()
    }
}
