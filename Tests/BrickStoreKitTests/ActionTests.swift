import Foundation
import Testing
@testable import BrickCore
@testable import BrickInventoryTools
@testable import BrickStoreKit

@Suite struct ActionValueTests {
    @Test func inventoryIDStrings() {
        let ids: [InventoryID] = [
            .library("Parts.bsx"), .library("a:b.bsx"), .recent(UUID()), .brickLink(.store), .brickLink(.order("1234")),
            .brickLink(.cart(sellerID: 42)), .brickLink(.wantedList(7)),
        ]
        for id in ids { #expect(InventoryID(id.description) == id, "\(id)") }
        #expect(InventoryID.library("Parts.bsx").description == "library:Parts.bsx")
        for bad in ["", "library:", "recent:nope", "bricklink:cart:x", "bricklink:order:", "other:1", "bricklink:shop"] {
            #expect(InventoryID(bad) == nil, "\(bad)")
        }
    }

    @Test func enumNames() {
        for status in BrickLink.Status.allCases { #expect(BrickLink.Status(actionValue: status.actionValue) == status) }
        for condition in BrickLink.Condition.allCases { #expect(BrickLink.Condition(actionValue: condition.actionValue.uppercased()) == condition) }
        for sub in BrickLink.SubCondition.allCases { #expect(BrickLink.SubCondition(actionValue: sub.actionValue) == sub) }
        for room in BrickLink.Stockroom.allCases { #expect(BrickLink.Stockroom(actionValue: room.actionValue.lowercased()) == room) }
        #expect(BrickLink.Status(actionValue: "maybe") == nil)
    }

    @Test func lotInfoIsSparse() throws {
        var lot = BrickLink.Lot()
        lot.quantity = 2
        let sparse = LotInfo(lot, row: 3)
        #expect(sparse.cost == nil && sparse.bulkQuantity == nil && sparse.tierPrices == nil && sparse.comments == nil)
        #expect(sparse.status == "include" && sparse.condition == "new")
        lot.tierPrices[0] = BrickLink.TierPrice(quantity: 10, price: 1)
        lot.cost = 0.5
        lot.stockroom = .b
        let full = LotInfo(lot, row: 3)
        #expect(full.tierPrices == [LotInfo.Tier(quantity: 10, price: 1)])
        #expect(full.cost == 0.5 && full.stockroom == "B")

        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let json = try #require(String(data: encoder.encode(sparse), encoding: .utf8))
        #expect(!json.contains("cost") && json.contains("\"item_id\""))
    }

    @Test func changesValidateBeforeChanging() throws {
        var lot = BrickLink.Lot()
        lot.quantity = 5
        for bad in [LotChanges(quantity: 10_000_000), LotChanges(price: -1), LotChanges(cost: .nan),
                    LotChanges(bulkQuantity: 0), LotChanges(sale: 101), LotChanges(sale: -100, remarks: "x")] {
            #expect(throws: ActionError.self) { try bad.apply(to: &lot, catalog: nil) }
        }
        #expect(lot.quantity == 5 && lot.remarks.isEmpty)
        #expect(throws: ActionError.catalogUnavailable) { try LotChanges(color: "Red").apply(to: &lot, catalog: nil) }
        try LotChanges(status: .extra, quantity: -3, price: 1.25, remarks: "Bin 4", retain: true).apply(to: &lot, catalog: nil)
        #expect(lot.status == .extra && lot.quantity == -3 && lot.price == 1.25 && lot.remarks == "Bin 4" && lot.retain)
    }
}

/// A workspace without a catalog (it can't be downloaded), over a temporary library.
@MainActor
func makeOfflineWorkspace(_ folder: TemporaryFolder) -> Workspace {
    let defaults = UserDefaults(suiteName: "BrickStoreKitTests-\(UUID().uuidString)")!
    return Workspace(catalog: CatalogStore(source: BrickStoreCatalogSource(remote: URL(string: "https://invalid.invalid/db")!), directory: folder.url.appending(path: "DB")),
                     library: Library(folderURL: folder.url.appending(path: "Library")),
                     recents: RecentFiles(defaults: defaults),
                     account: BrickLinkAccount(credentials: BrickLink.InMemoryCredentialStore(), orderCacheURL: nil),
                     pickProgress: PickProgress(store: DefaultsPickProgressStore(defaults: defaults)),
                     brickLinkFolderURL: folder.url.appending(path: "BrickLink"))
}

@MainActor @Suite struct InventoryActionTests {
    /// A library inventory copied from a fixture, with autosave off.
    func library(_ fixtureName: String, in workspace: Workspace) async throws -> InventoryID {
        await workspace.library.start()
        let item = try await workspace.library.create(named: "Fixture", data: fixture(fixtureName))
        workspace.document(for: item.id)?.autosaveDelay = nil
        workspace.document(for: item.id)?.undoManager.groupsByEvent = false
        return item.id
    }

    @Test func listAndRead() async throws {
        let folder = try TemporaryFolder()
        let workspace = makeOfflineWorkspace(folder)
        let actions = workspace.actions
        let id = try await library("imported.bsx", in: workspace)

        let created = try await actions.createInventory(named: "Empty")
        #expect(created.id == "library:Empty.bsx" && created.kind == .library && created.title == "Empty")
        let list = await actions.listInventories()
        #expect(Set(list.map(\.id)) == ["library:Fixture.bsx", "library:Empty.bsx"])

        let page = try await actions.readLots(id, offset: 1, limit: 2)
        let all = workspace.document(for: id)!.inventory.lots
        #expect(page.lots.map(\.row) == [1, 2])
        #expect(page.lots[0].itemID == all[1].itemID)
        #expect(page.remaining == all.count - 3)
        #expect(page.inventory.isOpen && page.inventory.lotCount == all.count && page.inventory.modified == false)
        #expect(try await actions.readLots(id, offset: 1_000).lots.isEmpty)

        await #expect(throws: ActionError.inventoryNotFound("library:Nope.bsx")) {
            try await actions.inventory(.library("Nope.bsx"))
        }
        await #expect(throws: ActionError.self) { try await actions.readLots(.library("Nope.bsx")) }
        #expect(workspace.documents[.library("Nope.bsx")] == nil)
    }

    @Test func editAndRemoveAreSingleValidatedUndoSteps() async throws {
        let folder = try TemporaryFolder()
        let workspace = makeOfflineWorkspace(folder)
        let actions = workspace.actions
        let id = try await library("imported.bsx", in: workspace)
        _ = try await actions.readLots(id)
        let document = try #require(workspace.document(for: id))
        let original = document.inventory.lots

        // One bad edit: nothing changes, nothing to undo.
        await #expect(throws: ActionError.invalidRow(99)) {
            try await actions.editLots([LotEdit(row: 0, changes: LotChanges(quantity: 1)), LotEdit(row: 99, changes: LotChanges(quantity: 2))], in: id)
        }
        await #expect(throws: ActionError.self) {
            try await actions.editLots([LotEdit(row: 0, changes: LotChanges(price: -2))], in: id)
        }
        #expect(!document.canUndo)

        let edited = try await actions.editLots([
            LotEdit(row: 1, changes: LotChanges(sale: 10, remarks: "Edited")),
            LotEdit(row: 0, changes: LotChanges(quantity: 77)),
            LotEdit(row: 0, changes: LotChanges(condition: .used)),
        ], in: id)
        #expect(edited.lots.map(\.row) == [0, 1])
        #expect(edited.lots[0].quantity == 77 && edited.lots[0].condition == "used")
        #expect(edited.lots[1].remarks == "Edited" && edited.lots[1].sale == 10)
        #expect(edited.inventory.modified == true)
        #expect(document.undoActionName == "Edit Lots")

        await #expect(throws: ActionError.duplicateRow(0)) { try await actions.removeLots(rows: [0, 0], from: id) }
        await #expect(throws: ActionError.nothingSupplied("rows")) { try await actions.removeLots(rows: [], from: id) }
        let removed = try await actions.removeLots(rows: [2, 0], from: id)
        #expect(removed.lots.map(\.row) == [2, 0])
        #expect(removed.inventory.lotCount == original.count - 2)
        #expect(document.inventory.lots.first?.id == original[1].id)

        document.undo()
        document.undo()
        #expect(document.inventory.lots == original)
    }

    @Test func saveAndSaveAs() async throws {
        let folder = try TemporaryFolder()
        let workspace = makeOfflineWorkspace(folder)
        let actions = workspace.actions
        let id = try await library("edited.bsx", in: workspace)
        _ = try await actions.editLots([LotEdit(row: 0, changes: LotChanges(comments: "Saved"))], in: id)
        let saved = try await actions.saveInventory(id)
        #expect(saved.id == id.description && saved.modified == false)

        let copy = try await actions.saveInventory(id, to: folder.url.appending(path: "Copy"))
        #expect(copy.kind == .recent && copy.title == "Copy")
        #expect(copy.filePath?.hasSuffix("/Copy.bsx") == true)
        let reopened = try await actions.readLots(try #require(copy.inventoryID))
        #expect(reopened.lots[0].comments == "Saved")

        let opened = try await actions.openInventory(at: folder.url.appending(path: "Copy.bsx"))
        #expect(opened.alreadyOpen && opened.inventory.id == copy.id)

        let bad = folder.url.appending(path: "bad.bsx")
        try Data("<html/>".utf8).write(to: bad)
        await #expect(throws: ActionError.self) { try await actions.openInventory(at: bad) }
        #expect(workspace.recents.entries.count == 1) // the failed file isn't remembered
    }

    @Test func showInventory() async throws {
        let folder = try TemporaryFolder()
        let workspace = makeOfflineWorkspace(folder)
        let id = try await library("imported.bsx", in: workspace)
        try await workspace.actions.showInventory(id)
        #expect(workspace.requestedInventory == id)
        await #expect(throws: ActionError.self) { try await workspace.actions.showInventory(.brickLink(.store)) }
    }
}

// MARK: - With the real catalog

@MainActor
enum CatalogWorkspace {
    /// One workspace over the real catalog for all tests (building its search index is slow in debug builds).
    static let shared: Task<Workspace, any Error> = Task { @MainActor in
        let (_, url) = try await Fixture.catalog.value
        let folder = FileManager.default.temporaryDirectory.appending(path: "BrickStoreKitTests-actions-\(UUID().uuidString)")
        let dbFolder = folder.appending(path: "DB")
        try FileManager.default.createDirectory(at: dbFolder, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: dbFolder.appending(path: BrickLink.Catalog.fileName), withDestinationURL: url)
        let defaults = UserDefaults(suiteName: "BrickStoreKitTests-\(UUID().uuidString)")!
        let workspace = Workspace(catalog: CatalogStore(source: BrickStoreCatalogSource(remote: URL(string: "https://invalid.invalid/db")!), directory: dbFolder),
                                  library: Library(folderURL: folder.appending(path: "Library")),
                                  recents: RecentFiles(defaults: defaults),
                                  account: BrickLinkAccount(credentials: BrickLink.InMemoryCredentialStore(), orderCacheURL: nil),
                                  brickLinkFolderURL: folder.appending(path: "BrickLink"))
        _ = try await workspace.actions.catalogSchema()
        return workspace
    }
}

@MainActor @Suite(.serialized) struct CatalogActionTests {
    @Test func schema() async throws {
        let schema = try await CatalogWorkspace.shared.value.actions.catalogSchema()
        #expect(schema.itemTypes.contains(.init(id: "P", name: "Part")))
        #expect(schema.colors.contains("Red") && schema.categories.contains("Brick") && !schema.relationships.isEmpty)
        // Every item type has an App Intents option.
        #expect(Set(schema.itemTypes.map(\.id)).isSubset(of: Set(ItemTypeOption.allCases.map(\.rawValue))))
    }

    @Test func query() async throws {
        let actions = try await CatalogWorkspace.shared.value.actions
        let bricks = try await actions.catalogQuery(CatalogQuery(itemName: "brick 2 x 4", itemType: "p", color: "Red"))
        #expect(bricks.items.contains { $0.id == "3001" })
        #expect(bricks.items.allSatisfy { $0.typeID == "P" && $0.name.localizedCaseInsensitiveContains("brick 2 x 4") })
        #expect(bricks.totalCount >= bricks.items.count)

        let byID = try await actions.catalogQuery(CatalogQuery(itemID: "3001", itemType: "Part", limit: 3))
        #expect(byID.items.first?.id == "3001" && byID.items.count == 3 && byID.totalCount > 3)
        #expect(byID.items.allSatisfy { $0.id.contains("3001") })

        let falcon = try await actions.catalogQuery(CatalogQuery(text: "Millennium Falcon", itemType: "S", yearMin: 2017, yearMax: 2017))
        #expect(falcon.items.contains { $0.id == "75192-1" })
        #expect(falcon.items.allSatisfy { ($0.yearReleased ?? 0) <= 2017 && ($0.yearLastProduced ?? $0.yearReleased ?? 0) >= 2017 })

        let related = try await actions.catalogQuery(CatalogQuery(relatedTo: ItemReference(id: "3001", itemType: "P")))
        #expect(!related.items.contains { $0.id == "3001" && $0.typeID == "P" })

        await #expect(throws: ActionError.unknownItemType("Spaceship")) { try await actions.catalogQuery(CatalogQuery(itemType: "Spaceship")) }
        await #expect(throws: ActionError.unknownColor("Plaid")) { try await actions.catalogQuery(CatalogQuery(color: "Plaid")) }
        await #expect(throws: ActionError.unknownCategory("zzzz")) { try await actions.catalogQuery(CatalogQuery(category: "zzzz")) }
        await #expect(throws: ActionError.unknownItemType("")) {
            try await actions.catalogQuery(CatalogQuery(relatedTo: ItemReference(id: "3001")))
        }

        let items = try await actions.catalogItems(["P3001", "S75192-1", "Pnope", ""])
        #expect(items.map(\.itemTypeAndID) == ["P3001", "S75192-1"])
    }

    @Test func priceGuideValidation() async throws {
        let actions = try await CatalogWorkspace.shared.value.actions
        // Resolution errors come back per entry without touching the network.
        let results = try await actions.priceGuides([
            PriceGuideRequest(item: ItemReference(id: "3001")),
            PriceGuideRequest(item: ItemReference(id: "nope")),
            PriceGuideRequest(item: ItemReference(id: "3001"), color: "Plaid"),
        ])
        #expect(results.map(\.itemID) == ["3001", "nope", "3001"])
        #expect(results.allSatisfy { $0.error != nil && $0.priceGuide == nil })
        #expect(results[0].error == ActionError.colorRequired(itemID: "3001").errorDescription)
        await #expect(throws: ActionError.nothingSupplied("items")) { try await actions.priceGuides([]) }
    }

    @Test func addLots() async throws {
        let workspace = try await CatalogWorkspace.shared.value
        let actions = workspace.actions
        let inventory = try await actions.createInventory(named: "Add", currencyCode: "EUR")
        let id = try #require(inventory.inventoryID)

        await #expect(throws: ActionError.colorRequired(itemID: "3001")) {
            try await actions.addLots([NewLot(item: ItemReference(id: "3001"))], to: id)
        }
        await #expect(throws: ActionError.itemNotFound(id: "75192-1", itemType: "Part")) {
            try await actions.addLots([NewLot(item: ItemReference(id: "75192-1"))], to: id)
        }
        let added = try await actions.addLots([
            NewLot(item: ItemReference(id: "3001"), values: LotChanges(color: "red", quantity: 12, price: 0.1)),
            NewLot(item: ItemReference(id: "75192-1", itemType: "Set"), values: LotChanges(color: "Red", condition: .used, quantity: 1)),
        ], to: id)
        #expect(added.lots.map(\.row) == [0, 1])
        #expect(added.lots[0].color == "Red" && added.lots[0].quantity == 12 && added.lots[0].itemName == "Brick 2 x 4")
        #expect(added.lots[1].color == "(Not Applicable)" && added.lots[1].condition == "used")
        #expect(added.inventory.lotCount == 2 && added.inventory.currencyCode == "EUR")

        let recolored = try await actions.editLots([LotEdit(row: 0, changes: LotChanges(color: .id(11)))], in: id)
        #expect(recolored.lots[0].color == "Black")
    }

    @Test func partOutImportAndExport() async throws {
        let workspace = try await CatalogWorkspace.shared.value
        let actions = workspace.actions

        let partOut = try await actions.importPartInventory(ItemReference(id: "75192-1"), quantity: 2, extraParts: .exclude)
        #expect(partOut.title == "Inventory for 75192-1")
        let lots = try await actions.readLots(try #require(partOut.inventoryID))
        #expect(lots.lots.count > 100 && lots.lots.allSatisfy { $0.status == "include" })
        await #expect(throws: ActionError.noPartInventory(itemID: "3001")) {
            try await actions.importPartInventory(ItemReference(id: "3001", itemType: "P"))
        }
        await #expect(throws: ActionError.invalidValue(field: "quantity", value: "0")) {
            try await actions.importPartInventory(ItemReference(id: "75192-1"), quantity: 0)
        }

        // BrickLink XML round trip, matching the desktop app's export byte for byte.
        let imported = try await actions.importBrickLinkXML(fixture("input.xml"), named: "Imported")
        let importedID = try #require(imported.inventory.inventoryID)
        let export = try await actions.brickLinkXML(importedID)
        #expect(export.xml == String(decoding: try fixture("imported-export.xml"), as: UTF8.self))
        #expect(export.exportedLots > 0)

        let folder = try TemporaryFolder()
        let written = try await actions.exportBrickLinkXML(importedID, rows: [0], to: folder.url.appending(path: "first"))
        #expect(written.exportedLots == 1 && written.filePath?.hasSuffix("first.xml") == true)
        #expect(try String(contentsOf: folder.url.appending(path: "first.xml"), encoding: .utf8) == written.xml)
        await #expect(throws: ActionError.invalidRow(-1)) { try await actions.brickLinkXML(importedID, rows: [-1]) }
        await #expect(throws: ActionError.self) { try await actions.importBrickLinkXML(Data("nope".utf8), named: "Bad") }
    }

    @Test func intentEntities() async throws {
        let actions = try await CatalogWorkspace.shared.value.actions
        let brick = try #require(try await actions.catalogItems(["P3001"]).first)
        let entity = ItemEntity(CatalogItem(brick))
        #expect(entity.id == "P3001" && entity.reference == ItemReference(id: "3001", itemType: "P"))
        let red = try #require(try await actions.catalog().color(.name("Red")))
        #expect(ColorEntity(red).reference == .id(red.id))
        #expect(ColorEntity.swatch(try #require(red.rgb))?.isEmpty == false)
    }
}
