#if os(macOS)
import Foundation

/// One MCP tool: BrickStore's name, description and input schema, mapped onto `WorkspaceActions`.
///
/// Names and argument names match BrickStore's `mcpapi.cpp`, so existing client setups and prompts
/// keep working. Divergences (see `AGENTS.md`): inventories are addressed by `id` from
/// `document_list` (the old `index` still works, as a position in that list); `document_import_ldraw`
/// isn't offered; `catalog_query` also takes `text` and `limit`; `document_create` takes a name and
/// currency; `document_export_bl_xml` returns the XML when there's no `file_path`.
struct MCPTool: Sendable {
    var name: String
    var description: String
    var inputSchema: JSONValue
    var permission: MCPPermissions
    var readOnly = false
    var destructive = false
    var run: @MainActor @Sendable (MCPArguments, WorkspaceActions) async throws -> MCPToolResult

    var listing: JSONValue {
        [
            "name": .string(name),
            "description": .string(description),
            "inputSchema": inputSchema,
            "annotations": ["readOnlyHint": .bool(readOnly), "destructiveHint": .bool(destructive), "openWorldHint": false],
        ]
    }

    /// Runs the tool; failures become error results the model can read and act on.
    @MainActor
    func call(_ arguments: MCPArguments, _ actions: WorkspaceActions) async -> MCPToolResult {
        do {
            return try await run(arguments, actions)
        } catch let error as MCPArgumentError {
            return .error(error.message)
        } catch let error as ActionError {
            return .error(error.errorDescription ?? String(describing: error))
        } catch is CancellationError {
            return .error("Cancelled")
        } catch {
            return .error(error.localizedDescription)
        }
    }

    static let all: [MCPTool] = [
        catalogQuery, catalogSchema, catalogPriceGuide, catalogPicture,
        documentList, documentRead,
        documentCreate, documentOpen, documentImportBrickLinkXML, documentImportPartInventory,
        documentAddLots, documentEditLots, documentRemoveLots,
        documentSave, documentExportBrickLinkXML,
    ]
}

// MARK: - Arguments

struct MCPArgumentError: Error, Equatable {
    var message: String
}

/// Typed access to `tools/call` arguments. Absent and `null` read as `nil`; numbers and booleans
/// sent as strings ("5", "true") are accepted, since models sometimes quote them.
struct MCPArguments: Sendable {
    var values: [String: JSONValue]

    init(_ values: [String: JSONValue]) { self.values = values }

    private func value(_ key: String) -> JSONValue? {
        guard let value = values[key], value != .null else { return nil }
        return value
    }

    func string(_ key: String) throws(MCPArgumentError) -> String? {
        guard let value = value(key) else { return nil }
        switch value {
        case let .string(s): return s
        case let .int(i): return String(i)
        default: throw MCPArgumentError(message: "\(key) must be a string")
        }
    }

    /// A non-empty, trimmed string, or `nil`.
    func text(_ key: String) throws(MCPArgumentError) -> String? {
        let s = try string(key)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return s.isEmpty ? nil : s
    }

    func requiredText(_ key: String) throws(MCPArgumentError) -> String {
        guard let s = try text(key) else { throw MCPArgumentError(message: "No \(key) supplied") }
        return s
    }

    func int(_ key: String) throws(MCPArgumentError) -> Int? {
        guard let value = value(key) else { return nil }
        if let i = value.intValue ?? value.stringValue.flatMap({ Int($0.trimmingCharacters(in: .whitespaces)) }) { return i }
        throw MCPArgumentError(message: "\(key) must be an integer")
    }

    func double(_ key: String) throws(MCPArgumentError) -> Double? {
        guard let value = value(key) else { return nil }
        if let d = value.doubleValue ?? value.stringValue.flatMap({ Double($0.trimmingCharacters(in: .whitespaces)) }) { return d }
        throw MCPArgumentError(message: "\(key) must be a number")
    }

    func bool(_ key: String) throws(MCPArgumentError) -> Bool? {
        guard let value = value(key) else { return nil }
        switch value {
        case let .bool(b): return b
        case .string("true"): return true
        case .string("false"): return false
        default: throw MCPArgumentError(message: "\(key) must be true or false")
        }
    }

    func array(_ key: String) throws(MCPArgumentError) -> [JSONValue]? {
        guard let value = value(key) else { return nil }
        guard let array = value.arrayValue else { throw MCPArgumentError(message: "\(key) must be an array") }
        return array
    }

    func objects(_ key: String) throws(MCPArgumentError) -> [MCPArguments] {
        guard let array = try array(key), !array.isEmpty else { throw MCPArgumentError(message: "No \(key) supplied") }
        return try array.map { element throws(MCPArgumentError) in
            guard let object = element.objectValue else { throw MCPArgumentError(message: "Each entry of \(key) must be an object") }
            return MCPArguments(object)
        }
    }

    func ints(_ key: String) throws(MCPArgumentError) -> [Int]? {
        guard let array = try array(key) else { return nil }
        return try array.map { element throws(MCPArgumentError) in
            guard let i = element.intValue else { throw MCPArgumentError(message: "\(key) must contain integers") }
            return i
        }
    }

    /// A color by name, or by BrickLink color id when given as a number.
    func color(_ key: String = "color") throws(MCPArgumentError) -> ColorReference? {
        if let id = value(key)?.intValue, id >= 0 { return .id(UInt32(id)) }
        return try text(key).map(ColorReference.name)
    }

    func item(defaultType: String? = nil) throws(MCPArgumentError) -> ItemReference {
        ItemReference(id: try requiredText("item_id"), itemType: try text("item_type") ?? defaultType)
    }

    func choice<T>(_ key: String, _ parse: (String) -> T?, hint: String) throws(MCPArgumentError) -> T? {
        guard let s = try text(key) else { return nil }
        guard let value = parse(s) else { throw MCPArgumentError(message: "Invalid \(key): use \(hint)") }
        return value
    }

    /// The writable lot fields (BrickStore's `applyLotFields`).
    func lotChanges() throws(MCPArgumentError) -> LotChanges {
        LotChanges(
            color: try color(),
            status: try choice("status", BrickLink.Status.init(actionValue:), hint: "include, exclude or extra"),
            condition: try choice("condition", BrickLink.Condition.init(actionValue:), hint: "new or used"),
            subCondition: try choice("sub_condition", BrickLink.SubCondition.init(actionValue:), hint: "none, complete, incomplete or sealed"),
            quantity: try int("quantity"),
            price: try double("price"),
            cost: try double("cost"),
            bulkQuantity: try int("bulk_quantity"),
            sale: try int("sale"),
            comments: try string("comments"),
            remarks: try string("remarks"),
            reserved: try string("reserved"),
            retain: try bool("retain"),
            stockroom: try choice("stockroom", BrickLink.Stockroom.init(actionValue:), hint: "none, A, B or C"),
            markerText: try string("marker_text"))
    }

    /// The inventory from `id` (an `InventoryID` string, or a title), else `index` into `document_list`.
    @MainActor
    func inventory(_ actions: WorkspaceActions) async throws -> InventoryID {
        if let text = try text("id") {
            if let id = InventoryID(text) { return id }
            let list = await actions.listInventories()
            if let match = list.first(where: { $0.title.caseInsensitiveCompare(text) == .orderedSame }), let id = match.inventoryID {
                return id
            }
            throw MCPArgumentError(message: "There’s no inventory “\(text)”: use document_list to find inventory ids")
        }
        if let index = try int("index") {
            let list = await actions.listInventories()
            guard list.indices.contains(index), let id = list[index].inventoryID else {
                throw MCPArgumentError(message: "Invalid document index \(index): use document_list to find inventory ids")
            }
            return id
        }
        throw MCPArgumentError(message: "No inventory supplied: pass its id from document_list")
    }

    func fileURL(_ key: String = "file_path") throws(MCPArgumentError) -> URL? {
        guard let path = try text(key) else { return nil }
        let expanded = (path as NSString).expandingTildeInPath
        guard expanded.hasPrefix("/") else { throw MCPArgumentError(message: "\(key) must be an absolute path") }
        return URL(filePath: expanded)
    }
}

// MARK: - Schemas

private enum Schema {
    static func object(_ properties: [String: JSONValue] = [:], required: [String] = []) -> JSONValue {
        var schema: [String: JSONValue] = ["type": "object", "properties": .object(properties)]
        if !required.isEmpty { schema["required"] = .array(required.map(JSONValue.string)) }
        return .object(schema)
    }

    static func string(_ description: String? = nil, enum values: [String]? = nil) -> JSONValue {
        var schema: [String: JSONValue] = ["type": "string"]
        if let description { schema["description"] = .string(description) }
        if let values { schema["enum"] = .array(values.map(JSONValue.string)) }
        return .object(schema)
    }

    static func integer(_ description: String? = nil) -> JSONValue {
        description.map { ["type": "integer", "description": .string($0)] } ?? ["type": "integer"]
    }

    static func number(_ description: String) -> JSONValue { ["type": "number", "description": .string(description)] }

    static func array(_ description: String, items: JSONValue) -> JSONValue {
        ["type": "array", "description": .string(description), "items": items]
    }

    /// `id` (preferred) or BrickStore's `index`.
    static let inventory: [String: JSONValue] = [
        "id": string("The inventory’s id, as returned by document_list (e.g. \"library:Parts.bsx\")"),
        "index": integer("Alternatively, the inventory’s position in the document_list result"),
    ]

    static func inventory(_ more: [String: JSONValue], required: [String] = []) -> JSONValue {
        object(inventory.merging(more) { $1 }, required: required)
    }

    static let filePath = "file_path"

    static let lotFields: [String: JSONValue] = [
        "color": string("Color name (case-insensitive), as listed by catalog_schema"),
        "status": string(enum: ["include", "exclude", "extra"]),
        "condition": string(enum: ["new", "used"]),
        "sub_condition": string(enum: ["none", "complete", "incomplete", "sealed"]),
        "quantity": integer(),
        "price": number("Unit price in the inventory’s currency"),
        "cost": number("Unit cost in the inventory’s currency"),
        "bulk_quantity": integer(),
        "sale": integer("Sale in percent (-99 to 100)"),
        "comments": string(),
        "remarks": string(),
        "reserved": string("BrickLink username this lot is reserved for"),
        "retain": ["type": "boolean"],
        "stockroom": string(enum: ["none", "A", "B", "C"]),
        "marker_text": string(),
    ]

    static let itemID = string("The item’s BrickLink ID (exact match, e.g. \"3001\"): use catalog_query to find item IDs")
    static let itemType = string("Item type as full name or single-letter BrickLink ID (default: Part)")
    static let colorForItem = string("Color name (case-insensitive), as listed by catalog_schema. Required for item types "
        + "that have colors (e.g. Part), ignored for those that do not (e.g. Set, Minifig).")
    static let itemAndColor = object(["item_id": itemID, "item_type": itemType, "color": colorForItem], required: ["item_id"])
}

// MARK: - Results

@MainActor
private func documentJSON(_ summary: InventorySummary, _ extra: [String: JSONValue] = [:]) throws -> MCPToolResult {
    var response = extra
    response["document"] = try JSONValue(encoding: summary)
    return .json(.object(response))
}

@MainActor
private func lotsJSON(_ result: LotsResult, key: String) throws -> MCPToolResult {
    try documentJSON(result.inventory, [key: JSONValue(encoding: result.lots)])
}

// MARK: - Catalog tools

extension MCPTool {
    static let catalogQuery = MCPTool(
        name: "catalog_query",
        description: "Search the BrickLink item catalog. All filter parameters are optional; combine them to narrow down "
            + "the result list. Returns up to \(WorkspaceActions.maxCatalogResults) matching items together with the total match count.",
        inputSchema: Schema.object([
            "text": Schema.string("Free-text search, as in BrickStore’s catalog browser: words match IDs and names in any "
                + "order, \"quoted phrases\" match exactly, -word excludes"),
            "item_id": Schema.string("Filter by item ID (case-insensitive partial match, e.g. \"3001\")"),
            "item_name": Schema.string("Filter by item name (case-insensitive partial match, e.g. \"Brick 2 x 4\")"),
            "item_type": Schema.string("Filter by item type: use the full name (e.g. \"Part\", \"Set\", \"Minifig\") or the "
                + "single-letter BrickLink ID (P, S, M, B, G, I, O, C)"),
            "category": Schema.string("Filter by category name (case-insensitive partial match)"),
            "color": Schema.string("Filter by color name (case-insensitive partial match). Only items available in the "
                + "specified color are returned."),
            "related_to_item_type": Schema.string("Item type of the reference item for relationship filtering (required "
                + "together with related_to_item_id)"),
            "related_to_item_id": Schema.string("Item ID of the reference item. Returns only items that share a relationship with this item."),
            "relationship": Schema.string("Relationship type name to filter on (case-insensitive partial match). Only "
                + "considered when related_to_item_id is also set."),
            "year_min": Schema.integer("Minimum year of production (inclusive). Matches items that were still being produced in or after this year."),
            "year_max": Schema.integer("Maximum year of production (inclusive). Matches items first released in or before this year."),
            "limit": Schema.integer("Maximum number of items to return (default and cap: \(WorkspaceActions.maxCatalogResults))"),
        ]),
        permission: .catalogRead, readOnly: true
    ) { args, actions in
        var query = CatalogQuery(text: try args.text("text"), itemID: try args.text("item_id"), itemName: try args.text("item_name"),
                                 itemType: try args.text("item_type"), category: try args.text("category"), color: try args.color(),
                                 relationship: try args.text("relationship"))
        if let relatedID = try args.text("related_to_item_id") {
            guard let relatedType = try args.text("related_to_item_type") else {
                throw MCPArgumentError(message: "related_to_item_type is missing: supply the item type of related_to_item_id, as listed by catalog_schema")
            }
            query.relatedTo = ItemReference(id: relatedID, itemType: relatedType)
        }
        query.yearMin = try args.int("year_min").flatMap { $0 > 0 ? $0 : nil }
        query.yearMax = try args.int("year_max").flatMap { $0 > 0 ? $0 : nil }
        if let limit = try args.int("limit"), limit > 0 { query.limit = limit }

        let result = try await actions.catalogQuery(query)
        var response: [String: JSONValue] = [
            "total_count": .int(result.totalCount),
            "returned_count": .int(result.items.count),
            "items": try JSONValue(encoding: result.items),
        ]
        if result.totalCount > result.items.count {
            response["note"] = .string("Results capped at \(result.items.count). Refine the filters to see all matches.")
        }
        return .json(.object(response))
    }

    static let catalogSchema = MCPTool(
        name: "catalog_schema",
        description: "Return the valid schema values for BrickLink catalog queries: all item types (single-letter ID + full "
            + "name), all category names, all color names, and all relationship type names.",
        inputSchema: Schema.object(),
        permission: .catalogRead, readOnly: true
    ) { _, actions in
        .json(try JSONValue(encoding: try await actions.catalogSchema()))
    }

    static let catalogPriceGuide = MCPTool(
        name: "catalog_price_guide",
        description: "Return the BrickLink price guide for one or more items: sold and currently-available quantities and "
            + "min/avg/qty-weighted-avg/max prices, both for the last 6 months and the current listings, for new and used "
            + "condition. Prices are in USD. Pass all the items you need in a single call: uncached guides are fetched from "
            + "BrickLink in one batched request, which is far more efficient than calling this tool repeatedly. Each result "
            + "entry carries either the price data or an \"error\" field, so one bad item does not fail the rest.",
        inputSchema: Schema.object([
            "items": Schema.array("The items to look up the price guide for", items: Schema.itemAndColor),
        ], required: ["items"]),
        permission: .catalogRead, readOnly: true
    ) { args, actions in
        let requests = try args.objects("items").map { item throws(MCPArgumentError) in
            PriceGuideRequest(item: ItemReference(id: try item.text("item_id") ?? "", itemType: try item.text("item_type")),
                              color: try item.color())
        }
        let results = try await actions.priceGuides(requests)
        return .json(["results": try JSONValue(encoding: results)])
    }

    static let catalogPicture = MCPTool(
        name: "catalog_picture",
        description: "Return the catalog picture of an item in a given color as a PNG image. If the image is not cached, "
            + "it is fetched from BrickLink, which may take a few seconds.",
        inputSchema: Schema.itemAndColor,
        permission: .catalogRead, readOnly: true
    ) { args, actions in
        let picture = try await actions.catalogPicture(try args.item(), color: try args.color())
        return .image(picture.data, mimeType: picture.mimeType, caption: picture.caption)
    }
}

// MARK: - Document tools

extension MCPTool {
    static let documentList = MCPTool(
        name: "document_list",
        description: "List BrickStore’s inventories: the library, recently opened files and downloaded BrickLink inventories "
            + "(store, orders, carts, wanted lists). Each entry has an id that the other document tools use to reference "
            + "it, plus title, kind, file path and whether it is open; lot count, currency code and modification state are "
            + "included for open inventories.",
        inputSchema: Schema.object(),
        permission: .documentRead, readOnly: true
    ) { _, actions in
        let list = await actions.listInventories()
        let documents = try list.enumerated().map { index, summary in
            guard case var .object(object) = try JSONValue(encoding: summary) else { return JSONValue.null }
            object["index"] = .int(index)
            return .object(object)
        }
        return .json(["count": .int(list.count), "documents": .array(documents)])
    }

    static let documentRead = MCPTool(
        name: "document_read",
        description: "Read the lots of an inventory, given its id from document_list (it is opened if needed). Returns up "
            + "to \(WorkspaceActions.maxLotsPerRead) lots per call; use offset to page through larger inventories. Each lot "
            + "has a row field: this is the lot's position in the unsorted inventory and is used to reference the lot in "
            + "other document tools. Prices are in the inventory's currency. Lot fields still at their default or empty "
            + "value are omitted.",
        inputSchema: Schema.inventory([
            "offset": Schema.integer("Start reading at this row (default: 0)"),
            "limit": Schema.integer("Maximum number of lots to return (default and cap: \(WorkspaceActions.maxLotsPerRead))"),
        ]),
        permission: .documentRead, readOnly: true
    ) { args, actions in
        let id = try await args.inventory(actions)
        let offset = max(0, try args.int("offset") ?? 0)
        let page = try await actions.readLots(id, offset: offset, limit: try args.int("limit") ?? WorkspaceActions.maxLotsPerRead)
        var extra: [String: JSONValue] = ["lots": try JSONValue(encoding: page.lots), "remaining": .int(page.remaining)]
        if page.remaining > 0 {
            let next = (page.lots.last?.row).map { $0 + 1 } ?? offset
            extra["note"] = .string("\(page.remaining) more lots available: repeat the call with offset \(next)")
        }
        return try documentJSON(page.inventory, extra)
    }

    static let documentCreate = MCPTool(
        name: "document_create",
        description: "Create a new, empty inventory in BrickStore’s library. Returns the new inventory, including the id "
            + "used to reference it in the other document tools.",
        inputSchema: Schema.object([
            "name": Schema.string("File name for the new inventory (default: Untitled)"),
            "currency_code": Schema.string("ISO currency code for its prices, e.g. \"EUR\" (default: the user’s currency)"),
        ]),
        permission: .documentOpen
    ) { args, actions in
        let name = try args.text("name") ?? String(localized: "Untitled")
        return try documentJSON(try await actions.createInventory(named: name, currencyCode: try args.text("currency_code")))
    }

    static let documentOpen = MCPTool(
        name: "document_open",
        description: "Open a BrickStore (BSX) file from the filesystem. If the file is already open, the existing inventory "
            + "is returned instead. BrickStore is sandboxed: if a file can’t be read, ask the user to open it in BrickStore "
            + "(File > Open), then use document_list. Use document_import_bl_xml for BrickLink XML files.",
        inputSchema: Schema.object([Schema.filePath: Schema.string("Absolute path of the BSX file to open")], required: [Schema.filePath]),
        permission: .documentOpen
    ) { args, actions in
        guard let url = try args.fileURL() else { throw MCPArgumentError(message: "No file_path supplied") }
        let result = try await actions.openInventory(at: url)
        return try documentJSON(result.inventory, result.alreadyOpen ? ["already_open": true] : [:])
    }

    static let documentImportBrickLinkXML = MCPTool(
        name: "document_import_bl_xml",
        description: "Import a BrickLink XML file into a new inventory in BrickStore’s library.",
        inputSchema: Schema.object([Schema.filePath: Schema.string("Absolute path of the BrickLink XML file to import")], required: [Schema.filePath]),
        permission: .documentOpen
    ) { args, actions in
        guard let url = try args.fileURL() else { throw MCPArgumentError(message: "No file_path supplied") }
        let result = try await actions.importBrickLinkXML(contentsOf: url)
        return try documentJSON(result.inventory, result.incompleteLots > 0 ? ["incomplete_lots": .int(result.incompleteLots)] : [:])
    }

    static let documentImportPartInventory = MCPTool(
        name: "document_import_part_inventory",
        description: "Part out a catalog item: creates a new inventory in BrickStore’s library containing the item's inventory.",
        inputSchema: Schema.object([
            "item_id": Schema.string("The item's BrickLink ID (exact match, e.g. \"75192-1\")"),
            "item_type": Schema.string("Item type as full name or single-letter BrickLink ID (default: Set)"),
            "color": Schema.string("Color name, only relevant for items in multiple colors"),
            "quantity": Schema.integer("How many times to part out the item (default: 1)"),
            "condition": Schema.string("Condition of the parts (default: new)", enum: ["new", "used"]),
            "extra_parts": Schema.string("Status for extra parts (default: extra)", enum: ["include", "exclude", "extra"]),
        ], required: ["item_id"]),
        permission: .documentOpen
    ) { args, actions in
        let summary = try await actions.importPartInventory(
            try args.item(defaultType: "S"), color: try args.color(), quantity: try args.int("quantity") ?? 1,
            condition: try args.choice("condition", BrickLink.Condition.init(actionValue:), hint: "new or used") ?? .new,
            extraParts: try args.choice("extra_parts", BrickLink.Status.init(actionValue:), hint: "include, exclude or extra") ?? .extra)
        return try documentJSON(summary)
    }

    static let documentAddLots = MCPTool(
        name: "document_add_lots",
        description: "Add new lots to an inventory, given its id from document_list. All lots are validated first and added "
            + "as a single undo step. Returns the added lots including their rows.",
        inputSchema: Schema.inventory([
            "lots": Schema.array("The lots to add", items: Schema.object(
                Schema.lotFields.merging(["item_id": Schema.itemID, "item_type": Schema.itemType]) { $1 },
                required: ["item_id"])),
        ], required: ["lots"]),
        permission: .documentEdit
    ) { args, actions in
        let id = try await args.inventory(actions)
        let lots = try args.objects("lots").map { lot throws(MCPArgumentError) in
            NewLot(item: try lot.item(), values: try lot.lotChanges())
        }
        return try lotsJSON(try await actions.addLots(lots, to: id), key: "added_lots")
    }

    static let documentEditLots = MCPTool(
        name: "document_edit_lots",
        description: "Edit existing lots of an inventory, given its id from document_list. Lots are referenced by their row "
            + "from document_read. Only the supplied fields are changed. All edits are validated first and applied as a "
            + "single undo step. Returns the edited lots.",
        inputSchema: Schema.inventory([
            "edits": Schema.array("The edits to apply, each referencing a lot by row", items: Schema.object(
                Schema.lotFields.merging(["row": Schema.integer("The lot's row, as returned by document_read")]) { $1 },
                required: ["row"])),
        ], required: ["edits"]),
        permission: .documentEdit
    ) { args, actions in
        let id = try await args.inventory(actions)
        let edits = try args.objects("edits").map { edit throws(MCPArgumentError) in
            guard let row = try edit.int("row") else { throw MCPArgumentError(message: "Each edit needs a row") }
            return LotEdit(row: row, changes: try edit.lotChanges())
        }
        return try lotsJSON(try await actions.editLots(edits, in: id), key: "edited_lots")
    }

    static let documentRemoveLots = MCPTool(
        name: "document_remove_lots",
        description: "Remove lots from an inventory, given its id from document_list. Lots are referenced by their row from "
            + "document_read. All rows are validated first and removed as a single undo step. The rows of the remaining "
            + "lots shift after a removal: call document_read again before further edits.",
        inputSchema: Schema.inventory([
            "rows": Schema.array("The rows of the lots to remove", items: Schema.integer()),
        ], required: ["rows"]),
        permission: .documentEdit, destructive: true
    ) { args, actions in
        let id = try await args.inventory(actions)
        guard let rows = try args.ints("rows"), !rows.isEmpty else { throw MCPArgumentError(message: "No rows supplied") }
        return try lotsJSON(try await actions.removeLots(rows: rows, from: id), key: "removed_lots")
    }

    static let documentSave = MCPTool(
        name: "document_save",
        description: "Save an inventory as BSX, given its id from document_list. Without file_path, unsaved changes are "
            + "written to its current file (BrickStore also saves automatically). With file_path, this behaves like \"Save "
            + "As\": a copy is written there and BrickStore continues with the copy, whose new id is returned.",
        inputSchema: Schema.inventory([
            Schema.filePath: Schema.string("Absolute path to save to (default: the inventory's current file)"),
        ]),
        permission: .documentSave
    ) { args, actions in
        let id = try await args.inventory(actions)
        return try documentJSON(try await actions.saveInventory(id, to: try args.fileURL()))
    }

    static let documentExportBrickLinkXML = MCPTool(
        name: "document_export_bl_xml",
        description: "Export an inventory as BrickLink XML (for BrickLink’s mass upload), given its id from document_list. "
            + "Exports all lots by default, or only the given rows. Writes the XML to file_path, or returns it when no "
            + "file_path is given.",
        inputSchema: Schema.inventory([
            Schema.filePath: Schema.string("Absolute path of the XML file to write (default: return the XML)"),
            "rows": Schema.array("Export only these rows (default: all lots)", items: Schema.integer()),
        ]),
        permission: .documentSave
    ) { args, actions in
        let id = try await args.inventory(actions)
        let rows = try args.ints("rows")
        let export: BrickLinkXMLExport
        if let url = try args.fileURL() {
            export = try await actions.exportBrickLinkXML(id, rows: rows, to: url)
        } else {
            export = try await actions.brickLinkXML(id, rows: rows)
        }
        var extra: [String: JSONValue] = ["exported_lots": .int(export.exportedLots)]
        if let path = export.filePath { extra["file_path"] = .string(path) } else { extra["xml"] = .string(export.xml) }
        if export.lotsWithErrors > 0 { extra["note"] = .string("\(export.lotsWithErrors) of the exported lots have input errors") }
        return try documentJSON(try await actions.inventory(id), extra)
    }
}
#endif
