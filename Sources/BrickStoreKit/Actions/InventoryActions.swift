import Foundation

// MARK: - Models

/// An inventory as the actions report it (MCP `document_list` entries).
public struct InventorySummary: Hashable, Sendable, Codable {
    public enum Kind: String, Hashable, Sendable, Codable {
        case library, recent, brickLink
    }

    /// `InventoryID.description`, e.g. `library:Parts.bsx`.
    public var id: String
    public var title: String
    public var kind: Kind
    public var filePath: String?
    /// Open in this session (the following are only known then).
    public var isOpen: Bool
    public var lotCount: Int?
    public var currencyCode: String?
    /// What the inventory is for (`Store`, `Collection`, `Build`, `Purchase`).
    public var purpose: BrickLink.InventoryPurpose?
    /// Has changes that aren't saved yet (they autosave after a moment).
    public var modified: Bool?

    public var inventoryID: InventoryID? { InventoryID(id) }
}

/// A lot as the actions report it (MCP `document_read`). Values at their default are left out.
public struct LotInfo: Hashable, Sendable, Codable {
    public struct Tier: Hashable, Sendable, Codable {
        public var quantity: Int
        public var price: Double
    }

    /// Position in the inventory's lot order; addresses the lot in other actions.
    public var row: Int
    public var itemID: String
    public var itemName: String
    public var itemType: String
    public var color: String
    public var category: String
    public var status: String
    public var condition: String
    public var subCondition: String?
    public var quantity: Int
    public var price: Double
    public var cost: Double?
    public var bulkQuantity: Int?
    public var sale: Int?
    public var tierPrices: [Tier]?
    public var comments: String?
    public var remarks: String?
    public var reserved: String?
    public var lotID: UInt32?
    public var retain: Bool?
    public var stockroom: String?
    public var markerText: String?
    /// The item or color isn't in the catalog.
    public var incomplete: Bool?

    public init(_ lot: BrickLink.Lot, row: Int) {
        func nonEmpty(_ s: String) -> String? { s.isEmpty ? nil : s }
        self.row = row
        itemID = lot.itemID
        itemName = lot.itemName
        itemType = lot.itemTypeName
        color = lot.colorName
        category = lot.categoryName
        status = lot.status.actionValue
        condition = lot.condition.actionValue
        subCondition = lot.subCondition == .none ? nil : lot.subCondition.actionValue
        quantity = lot.quantity
        price = lot.price
        cost = fuzzyIsNull(lot.cost) ? nil : lot.cost
        bulkQuantity = lot.bulkQuantity > 1 ? lot.bulkQuantity : nil
        sale = lot.sale == 0 ? nil : lot.sale
        let tiers = lot.tierPrices.prefix { $0.quantity != 0 }.map { Tier(quantity: $0.quantity, price: $0.price) }
        tierPrices = tiers.isEmpty ? nil : tiers
        comments = nonEmpty(lot.comments)
        remarks = nonEmpty(lot.remarks)
        reserved = nonEmpty(lot.reserved)
        lotID = lot.lotID == 0 ? nil : lot.lotID
        retain = lot.retain ? true : nil
        stockroom = lot.stockroom == .none ? nil : lot.stockroom.actionValue
        markerText = nonEmpty(lot.markerText)
        incomplete = lot.isIncomplete ? true : nil
    }
}

/// Writable lot values; `nil` leaves a value alone (MCP lot fields).
public struct LotChanges: Hashable, Sendable {
    public var color: ColorReference?
    public var status: BrickLink.Status?
    public var condition: BrickLink.Condition?
    public var subCondition: BrickLink.SubCondition?
    public var quantity: Int?
    /// Unit price in the inventory's currency.
    public var price: Double?
    /// Unit cost in the inventory's currency.
    public var cost: Double?
    public var bulkQuantity: Int?
    /// Percent, -99…100.
    public var sale: Int?
    public var comments: String?
    public var remarks: String?
    /// BrickLink username the lot is reserved for.
    public var reserved: String?
    public var retain: Bool?
    public var stockroom: BrickLink.Stockroom?
    public var markerText: String?

    public init(color: ColorReference? = nil, status: BrickLink.Status? = nil, condition: BrickLink.Condition? = nil,
                subCondition: BrickLink.SubCondition? = nil, quantity: Int? = nil, price: Double? = nil, cost: Double? = nil,
                bulkQuantity: Int? = nil, sale: Int? = nil, comments: String? = nil, remarks: String? = nil,
                reserved: String? = nil, retain: Bool? = nil, stockroom: BrickLink.Stockroom? = nil, markerText: String? = nil) {
        self.color = color
        self.status = status
        self.condition = condition
        self.subCondition = subCondition
        self.quantity = quantity
        self.price = price
        self.cost = cost
        self.bulkQuantity = bulkQuantity
        self.sale = sale
        self.comments = comments
        self.remarks = remarks
        self.reserved = reserved
        self.retain = retain
        self.stockroom = stockroom
        self.markerText = markerText
    }

    /// Validates everything, then changes `lot` (nothing changes if it throws).
    func apply(to lot: inout BrickLink.Lot, database: BrickLink.Database?) throws(ActionError) {
        var edited = lot
        if let color {
            guard let database else { throw .catalogUnavailable }
            edited.color = try database.resolveColor(color)
        }
        if let status { edited.status = status }
        if let condition { edited.condition = condition }
        if let subCondition { edited.subCondition = subCondition }
        if let stockroom { edited.stockroom = stockroom }
        if let quantity {
            guard abs(quantity) <= BrickLink.InventoryEdit.maxQuantity else { throw .invalidValue(field: "quantity", value: String(quantity)) }
            edited.quantity = quantity
        }
        if let price {
            guard price.isFinite, price >= 0 else { throw .invalidValue(field: "price", value: String(price)) }
            edited.price = price
        }
        if let cost {
            guard cost.isFinite, cost >= 0 else { throw .invalidValue(field: "cost", value: String(cost)) }
            edited.cost = cost
        }
        if let bulkQuantity {
            guard bulkQuantity >= 1 else { throw .invalidValue(field: "bulk quantity", value: String(bulkQuantity)) }
            edited.bulkQuantity = bulkQuantity
        }
        if let sale {
            guard (-99 ... 100).contains(sale) else { throw .invalidValue(field: "sale", value: String(sale)) }
            edited.sale = sale
        }
        if let comments { edited.comments = comments }
        if let remarks { edited.remarks = remarks }
        if let reserved { edited.reserved = reserved }
        if let retain { edited.retain = retain }
        if let markerText { edited.markerText = markerText }
        lot = edited
    }
}

/// A lot to add: an item plus its values (MCP `document_add_lots` entries).
public struct NewLot: Hashable, Sendable {
    /// Defaults to a Part when the type is left out.
    public var item: ItemReference
    /// `color` is required for item types with colors, ignored otherwise.
    public var values: LotChanges

    public init(item: ItemReference, values: LotChanges = LotChanges()) {
        self.item = item
        self.values = values
    }
}

/// Changes to the lot in `row` (MCP `document_edit_lots` entries).
public struct LotEdit: Hashable, Sendable {
    public var row: Int
    public var changes: LotChanges

    public init(row: Int, changes: LotChanges) {
        self.row = row
        self.changes = changes
    }
}

public struct LotPage: Hashable, Sendable, Codable {
    public var inventory: InventorySummary
    public var lots: [LotInfo]
    /// Lots after this page (read again with `offset` = last row + 1).
    public var remaining: Int
}

/// The result of actions that change lots.
public struct LotsResult: Hashable, Sendable, Codable {
    public var inventory: InventorySummary
    /// The added, edited or removed lots (removed ones with their rows before removal).
    public var lots: [LotInfo]
}

public struct OpenResult: Hashable, Sendable, Codable {
    public var inventory: InventorySummary
    public var alreadyOpen: Bool
}

public struct ImportResult: Hashable, Sendable, Codable {
    public var inventory: InventorySummary
    /// Lots whose item or color isn't in the catalog (kept, but incomplete).
    public var incompleteLots: Int
}

public struct BrickLinkXMLExport: Hashable, Sendable, Codable {
    public var xml: String
    /// Lots written: excluded and incomplete lots are skipped.
    public var exportedLots: Int
    /// Exported lots with input errors (e.g. no price or quantity).
    public var lotsWithErrors: Int
    /// Where it was written, if it was.
    public var filePath: String?
}

// MARK: - Enum names

extension BrickLink.Status {
    /// `include`, `exclude`, `extra`.
    public var actionValue: String {
        switch self { case .include: "include"; case .exclude: "exclude"; case .extra: "extra" }
    }

    public init?(actionValue: String) {
        guard let value = Self.allCases.first(where: { $0.actionValue.caseInsensitiveCompare(actionValue) == .orderedSame }) else { return nil }
        self = value
    }
}

extension BrickLink.Condition {
    /// `new`, `used`.
    public var actionValue: String { switch self { case .new: "new"; case .used: "used"; case .any: "any" } }

    public init?(actionValue: String) {
        guard let value = Self.allCases.first(where: { $0.actionValue.caseInsensitiveCompare(actionValue) == .orderedSame }) else { return nil }
        self = value
    }
}

extension BrickLink.SubCondition {
    /// `none`, `complete`, `incomplete`, `sealed`.
    public var actionValue: String {
        switch self { case .none: "none"; case .complete: "complete"; case .incomplete: "incomplete"; case .sealed: "sealed" }
    }

    public init?(actionValue: String) {
        guard let value = Self.allCases.first(where: { $0.actionValue.caseInsensitiveCompare(actionValue) == .orderedSame }) else { return nil }
        self = value
    }
}

extension BrickLink.Stockroom {
    /// `none`, `A`, `B`, `C`.
    public var actionValue: String {
        switch self { case .none: "none"; case .a: "A"; case .b: "B"; case .c: "C" }
    }

    public init?(actionValue: String) {
        guard let value = Self.allCases.first(where: { $0.actionValue.caseInsensitiveCompare(actionValue) == .orderedSame }) else { return nil }
        self = value
    }
}

// MARK: - Actions

extension WorkspaceActions {
    /// Every inventory: library files, recent files and BrickLink working copies (MCP `document_list`).
    public func listInventories() async -> [InventorySummary] {
        await prepare()
        let ids = workspace.library.items.map(\.id)
            + workspace.recents.entries.map { InventoryID.recent($0.id) }
            + workspace.brickLinkCopies.keys.sorted { $0.fileName < $1.fileName }.map(InventoryID.brickLink)
        return ids.map(summary)
    }

    /// One inventory's summary, without opening it.
    public func inventory(_ id: InventoryID) async throws -> InventorySummary {
        await prepare()
        guard exists(id) else { throw ActionError.inventoryNotFound(id.description) }
        return summary(id)
    }

    /// Lots `offset ..< offset + limit` (MCP `document_read`; `limit` is capped at `maxLotsPerRead`).
    public func readLots(_ id: InventoryID, offset: Int = 0, limit: Int = WorkspaceActions.maxLotsPerRead) async throws -> LotPage {
        let document = try await loadedDocument(id)
        let lots = document.inventory.lots
        let start = min(max(offset, 0), lots.count)
        let count = limit <= 0 ? Self.maxLotsPerRead : min(limit, Self.maxLotsPerRead)
        let end = min(start + count, lots.count)
        return LotPage(inventory: summary(id), lots: (start ..< end).map { LotInfo(lots[$0], row: $0) },
                       remaining: lots.count - end)
    }

    /// A new, empty library inventory (MCP `document_create`).
    public func createInventory(named name: String = String(localized: "Untitled"), currencyCode: String? = nil) async throws -> InventorySummary {
        await prepare()
        let id = try await workspace.newInventory(named: name, currencyCode: currencyCode)
        return summary(id)
    }

    /// Opens a `.bsx` file: library files by name, others in place as recents (MCP `document_open`).
    public func openInventory(at url: URL) async throws -> OpenResult {
        await prepare()
        let id = try workspace.open(url)
        let alreadyOpen = workspace.documents[id] != nil
        do {
            _ = try await loadedDocument(id)
        } catch {
            if !alreadyOpen {
                workspace.documents[id] = nil
                if case let .recent(uuid) = id { workspace.recents.remove(uuid) }
            }
            throw error
        }
        return OpenResult(inventory: summary(id), alreadyOpen: alreadyOpen)
    }

    /// Asks the app to show an inventory (`Workspace.requestedInventory`).
    public func showInventory(_ id: InventoryID) async throws {
        await prepare()
        guard exists(id) else { throw ActionError.inventoryNotFound(id.description) }
        workspace.requestedInventory = id
    }

    /// Saves unsaved changes, or with `url`, saves a copy there and continues with the copy, like
    /// Save As (MCP `document_save`). Returns the inventory now being edited.
    public func saveInventory(_ id: InventoryID, to url: URL? = nil) async throws -> InventorySummary {
        let document = try await loadedDocument(id)
        guard var url else {
            await document.save()
            if let error = document.saveError { throw ActionError.writeFailed(path: document.fileURL.path(percentEncoded: false), reason: error) }
            return summary(id)
        }
        if url.pathExtension.lowercased() != Library.fileExtension { url.appendPathExtension(Library.fileExtension) }
        let path = url.standardizedFileURL.path(percentEncoded: false)
        if workspace.documents.values.contains(where: { $0 !== document && $0.fileURL.standardizedFileURL.path(percentEncoded: false) == path }) {
            throw ActionError.fileInUse(path)
        }
        try await write(document.bsxData(), to: url)
        let newID = try workspace.open(url)
        workspace.documents[newID] = nil // load the copy afresh
        return summary(newID)
    }

    /// Adds lots as one undo step, after validating all of them (MCP `document_add_lots`).
    public func addLots(_ lots: [NewLot], to id: InventoryID) async throws -> LotsResult {
        guard !lots.isEmpty else { throw ActionError.nothingSupplied("lots") }
        let db = try await database()
        let document = try await loadedDocument(id)
        let new = try lots.map { spec throws(ActionError) in
            let item = try db.resolveItem(spec.item)
            var lot = BrickLink.Lot(item: item, color: try db.resolveLotColor(spec.values.color, for: item))
            var values = spec.values
            values.color = nil
            try values.apply(to: &lot, database: db)
            return lot
        }
        let result = try document.apply(.add(new))
        let rows = document.inventory.lots.enumerated().filter { result.insertedLots.contains($0.element.id) }
        return LotsResult(inventory: summary(id), lots: rows.map { LotInfo($0.element, row: $0.offset) })
    }

    /// Edits lots as one undo step, after validating every edit (MCP `document_edit_lots`).
    public func editLots(_ edits: [LotEdit], in id: InventoryID) async throws -> LotsResult {
        guard !edits.isEmpty else { throw ActionError.nothingSupplied("edits") }
        let document = try await loadedDocument(id)
        let db = edits.contains { $0.changes.color != nil } ? try await database() : workspace.database.database
        var lots = document.inventory.lots
        for edit in edits {
            guard lots.indices.contains(edit.row) else { throw ActionError.invalidRow(edit.row) }
            try edit.changes.apply(to: &lots[edit.row], database: db)
        }
        let rows = Set(edits.map(\.row))
        let changed = Dictionary(uniqueKeysWithValues: rows.map { (lots[$0].id, lots[$0]) })
        try document.apply(.update(Set(changed.keys), actionName: String(localized: "Edit Lots")) { lot, _ in
            if let new = changed[lot.id] { lot = new }
        })
        let current = document.inventory.lots
        return LotsResult(inventory: summary(id), lots: rows.sorted().map { LotInfo(current[$0], row: $0) })
    }

    /// Removes lots as one undo step (MCP `document_remove_lots`). The rows after them shift.
    public func removeLots(rows: [Int], from id: InventoryID) async throws -> LotsResult {
        guard !rows.isEmpty else { throw ActionError.nothingSupplied("rows") }
        let document = try await loadedDocument(id)
        let lots = document.inventory.lots
        var seen = Set<Int>()
        for row in rows {
            guard lots.indices.contains(row) else { throw ActionError.invalidRow(row) }
            guard seen.insert(row).inserted else { throw ActionError.duplicateRow(row) }
        }
        let removed = rows.map { LotInfo(lots[$0], row: $0) }
        try document.apply(.remove(Set(rows.map { lots[$0].id })))
        return LotsResult(inventory: summary(id), lots: removed)
    }

    /// Imports BrickLink XML into a new library inventory (MCP `document_import_bl_xml`).
    public func importBrickLinkXML(_ data: Data, named name: String) async throws -> ImportResult {
        let db = try? await database()
        let imported: BrickLink.XMLImport
        do {
            imported = try BrickLink.importXML(data, database: db)
        } catch {
            throw ActionError.invalidFile(String(describing: error))
        }
        let id = try await workspace.saveToLibrary(imported.inventory, named: name)
        return ImportResult(inventory: summary(id), incompleteLots: imported.report.invalidLotCount)
    }

    /// Imports a BrickLink XML file, named after the file.
    public func importBrickLinkXML(contentsOf url: URL) async throws -> ImportResult {
        try await importBrickLinkXML(read(url), named: url.deletingPathExtension().lastPathComponent)
    }

    /// Parts out a catalog item into a new library inventory, "Inventory for <ID>"
    /// (MCP `document_import_part_inventory`). The item type defaults to Set.
    public func importPartInventory(_ reference: ItemReference, color: ColorReference? = nil, quantity: Int = 1,
                                    condition: BrickLink.Condition = .new, extraParts: BrickLink.Status = .extra,
                                    named name: String? = nil) async throws -> InventorySummary {
        let db = try await database()
        let item = try db.resolveItem(reference, defaultType: "S")
        guard item.hasInventory else { throw ActionError.noPartInventory(itemID: item.id) }
        let color = try color.map { reference throws(ActionError) in try db.resolveColor(reference) }
        guard quantity != 0, abs(quantity) <= BrickLink.InventoryEdit.maxQuantity else {
            throw ActionError.invalidValue(field: "quantity", value: String(quantity))
        }
        var inventory = BrickLink.Inventory(partingOut: item, color: color,
                                            options: BrickLink.PartOutOptions(quantity: quantity, condition: condition, extraParts: extraParts))
        inventory.currencyCode = Locale.current.currency?.identifier ?? "USD"
        let title = name ?? String(localized: "Inventory for \(item.id)")
        let fileName = title.replacing("/", with: "-").replacing(":", with: "-")
        return summary(try await workspace.saveToLibrary(inventory, named: fileName))
    }

    /// BrickLink mass-upload XML for all lots, or the given rows (MCP `document_export_bl_xml`).
    public func brickLinkXML(_ id: InventoryID, rows: [Int]? = nil) async throws -> BrickLinkXMLExport {
        let document = try await loadedDocument(id)
        let lots = document.inventory.lots
        var selected = lots
        if let rows {
            guard !rows.isEmpty else { throw ActionError.nothingSupplied("rows") }
            selected = try rows.map { row throws(ActionError) in
                guard lots.indices.contains(row) else { throw .invalidRow(row) }
                return lots[row]
            }
        }
        let exported = selected.filter { $0.incomplete == nil && $0.status != .exclude }
        let errors = exported.count(where: { !$0.errorFields.isEmpty })
        return BrickLinkXMLExport(xml: selected.brickLinkXML(database: workspace.database.database),
                                  exportedLots: exported.count, lotsWithErrors: errors)
    }

    /// Writes BrickLink XML to `url` (`.xml` is appended if missing).
    public func exportBrickLinkXML(_ id: InventoryID, rows: [Int]? = nil, to url: URL) async throws -> BrickLinkXMLExport {
        var export = try await brickLinkXML(id, rows: rows)
        var url = url
        if url.pathExtension.lowercased() != "xml" { url.appendPathExtension("xml") }
        try await write(Data(export.xml.utf8), to: url)
        export.filePath = url.path(percentEncoded: false)
        return export
    }

    // MARK: Helpers

    func exists(_ id: InventoryID) -> Bool {
        if workspace.documents[id] != nil { return true }
        switch id {
        case let .library(fileName): return workspace.library.item(named: fileName) != nil
        case let .recent(uuid): return workspace.recents.entry(uuid) != nil
        case let .brickLink(source): return workspace.brickLinkCopies[source] != nil
        }
    }

    func summary(_ id: InventoryID) -> InventorySummary {
        let document = workspace.documents[id]
        let kind: InventorySummary.Kind, path: String?
        switch id {
        case let .library(fileName):
            kind = .library
            path = workspace.library.url(forFileName: fileName)?.path(percentEncoded: false)
        case let .recent(uuid):
            kind = .recent
            path = document?.fileURL.path(percentEncoded: false) ?? workspace.recents.entry(uuid).flatMap { _ in
                try? workspace.recents.url(for: uuid).path(percentEncoded: false)
            }
        case .brickLink:
            kind = .brickLink
            path = nil
        }
        let ready = document?.state == .ready
        return InventorySummary(id: id.description, title: document?.title ?? workspace.title(for: id) ?? id.description,
                                kind: kind, filePath: path, isOpen: document != nil,
                                lotCount: ready ? document?.inventory.lots.count : nil,
                                currencyCode: ready ? document?.inventory.currencyCode : nil,
                                purpose: ready ? document?.purpose : nil,
                                modified: ready ? document?.hasUnsavedChanges : nil)
    }

    /// The document for `id`, opened and loaded.
    func loadedDocument(_ id: InventoryID) async throws -> InventoryDocument {
        await prepare()
        let wasOpen = workspace.documents[id] != nil
        guard exists(id) || id.isLibrary, let document = workspace.document(for: id) else {
            throw ActionError.inventoryNotFound(id.description)
        }
        for await state in Observations({ @MainActor in document.state }) where state != .loading {
            break
        }
        if case let .failed(reason) = document.state {
            if !wasOpen { workspace.documents[id] = nil } // let a later attempt try again
            throw ActionError.inventoryUnavailable(title: document.title, reason: reason)
        }
        return document
    }

    private func read(_ url: URL) async throws -> Data {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        do {
            return try await Task.detached { try FileCoordination.read(url).data }.value
        } catch {
            throw ActionError.readFailed(path: url.path(percentEncoded: false), reason: error.localizedDescription)
        }
    }

    private func write(_ data: Data, to url: URL) async throws {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        do {
            _ = try await Task.detached { try FileCoordination.write(data, to: url) }.value
        } catch {
            throw ActionError.writeFailed(path: url.path(percentEncoded: false), reason: error.localizedDescription)
        }
    }
}

extension InventoryID {
    /// Library files can be opened before the library lists them (just created/saved).
    fileprivate var isLibrary: Bool {
        if case .library = self { true } else { false }
    }
}
