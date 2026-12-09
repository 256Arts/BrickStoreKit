import Foundation
import Testing
@testable import BrickCore
@testable import BrickInventoryTools
@testable import BrickStoreKit

@Suite struct PurposeTests {
    private func lot(_ itemID: String, quantity: Int, have: Int = 0, lotID: UInt32 = 0) -> BrickLink.Lot {
        var lot = BrickLink.Lot()
        var incomplete = BrickLink.Incomplete()
        incomplete.itemID = itemID
        incomplete.itemTypeID = "P"
        incomplete.colorID = 5
        lot.incomplete = incomplete
        lot.quantity = quantity
        lot.have = have
        lot.lotID = lotID
        return lot
    }

    @Test func purposeAndHaveRoundTripThroughBSX() throws {
        for purpose in BrickLink.InventoryPurpose.allCases {
            var inventory = BrickLink.Inventory(lots: [lot("3001", quantity: 40, have: 12)])
            inventory.purpose = purpose
            let data = inventory.bsxData(changelogID: 0)
            #expect(text(data).contains("<Inventory Currency=\"USD\" Purpose=\"\(purpose.rawValue)\">"))
            let read = try BrickLink.Inventory(bsx: data, catalog: nil)
            #expect(read.recordedPurpose == purpose)
            #expect(read.purpose == purpose)
            #expect(read.lots.map(\.have) == [12])
            #expect(read.bsxData(changelogID: 0) == data)
        }
    }

    /// Desktop BrickStore files don't record a purpose: it's inferred, and a re-save writes none.
    @Test func filesWithoutPurposeInferItAndStayByteCompatible() throws {
        let data = try fixture("imported.bsx")
        let inventory = try BrickLink.Inventory(bsx: data, catalog: nil)
        #expect(inventory.recordedPurpose == nil)
        #expect(inventory.purpose == .store) // it has lot ids
        #expect(!text(inventory.bsxData(changelogID: fixtureChangelogID)).contains("Purpose="))
        #expect(!text(inventory.bsxData(changelogID: fixtureChangelogID)).contains("<Have>"))

        var collection = BrickLink.Inventory(lots: [lot("3001", quantity: 1)])
        #expect(collection.purpose == .collection)
        collection.lots.append(lot("3002", quantity: 1, lotID: 7))
        #expect(collection.purpose == .store)
        collection.purpose = .collection
        #expect(collection.purpose == .collection) // recorded now: lot ids don't change it
    }

    @Test func importInfersPurpose() throws {
        let store = try BrickLink.importXML(fixture("input.xml"), catalog: nil)
        #expect(store.purpose == .store)
        #expect(store.inventory.recordedPurpose == .store)

        let wanted = Data("""
            <INVENTORY><ITEM><ITEMID>3001</ITEMID><ITEMTYPE>P</ITEMTYPE><COLOR>5</COLOR>\
            <MINQTY>40</MINQTY><QTYFILLED>12</QTYFILLED></ITEM></INVENTORY>
            """.utf8)
        let build = try BrickLink.importXML(wanted, catalog: nil)
        #expect(build.purpose == .build)
        #expect(build.lots.map(\.quantity) == [40] && build.lots.map(\.have) == [12])

        let plain = Data("<INVENTORY><ITEM><ITEMID>3001</ITEMID><ITEMTYPE>P</ITEMTYPE><COLOR>5</COLOR><QTY>2</QTY></ITEM></INVENTORY>".utf8)
        #expect(try BrickLink.importXML(plain, catalog: nil).purpose == .collection)
        #expect(try BrickLink.importXML(plain, source: .store, catalog: nil).purpose == .store)
        #expect(try BrickLink.importInventory(plain, format: .brickLinkXML, catalog: nil).purpose == .collection)
    }

    @Test func haveIsNotAStoreChangeButIsKept() {
        var inventory = BrickLink.Inventory(lots: [lot("3001", quantity: 40, lotID: 1)])
        inventory.lots[0].have = 10
        #expect(inventory.changedLots.isEmpty)
        #expect(inventory.hasChanges) // replacing the lots would lose it
        inventory.lots[0].have = -3
        #expect(inventory.lots[0].have == 0)
    }

    @Test func haveProgressCapsPerLot() {
        var excluded = lot("3003", quantity: 100)
        excluded.status = .exclude
        let inventory = BrickLink.Inventory(lots: [
            lot("3001", quantity: 40, have: 50), lot("3002", quantity: 20, have: 5), excluded,
        ])
        let progress = inventory.haveProgress
        #expect(progress.need == 60 && progress.have == 45)
        #expect(progress.completeLots == 1 && progress.lots == 2)
        #expect(progress.fraction == 0.75 && !progress.isComplete)
        #expect(BrickLink.Inventory().haveProgress.fraction == 1)
    }
}

@MainActor @Suite struct WorkspacePurposeTests {
    @Test func newInventoriesAreCollectionsAndImportsRecordTheirPurpose() async throws {
        let folder = try TemporaryFolder()
        let library = Library(folderURL: folder.url.appending(path: "Library"))
        let catalog = CatalogStore(source: BrickStoreCatalogSource(remote: URL(string: "https://invalid.invalid/db")!), directory: folder.url.appending(path: "DB"))
        let workspace = Workspace(catalog: catalog, library: library,
                                  recents: RecentFiles(defaults: UserDefaults(suiteName: "BrickStoreKitTests-\(UUID().uuidString)")!),
                                  account: BrickLinkAccount(credentials: BrickLink.InMemoryCredentialStore(), orderCacheURL: nil),
                                  brickLinkFolderURL: folder.url.appending(path: "BrickLink"))

        let id = try await workspace.newInventory(named: "Untitled")
        let document = try #require(workspace.document(for: id))
        await document.load(catalog: nil)
        #expect(document.inventory.recordedPurpose == .collection)
        #expect(document.canChangePurpose)

        document.setPurpose(.build)
        #expect(document.purpose == .build && document.undoActionName == "Change Purpose")
        await document.save()
        let url = try #require(library.url(forFileName: "Untitled.bsx"))
        #expect(try BrickLink.Inventory(bsx: Data(contentsOf: url), catalog: nil).purpose == .build)
        document.undo()
        #expect(document.purpose == .collection)

        // An inferred purpose is recorded when saved to the library, so it can't flip later.
        let imported = try BrickLink.importXML(fixture("input.xml"), catalog: nil)
        var inventory = imported.inventory
        inventory.recordedPurpose = nil
        let saved = try await workspace.saveToLibrary(inventory, named: "Upload")
        guard case let .library(fileName) = saved else { Issue.record("not a library id"); return }
        let savedURL = try #require(library.url(forFileName: fileName))
        #expect(try BrickLink.Inventory(bsx: Data(contentsOf: savedURL), catalog: nil).recordedPurpose == .store)
    }
}
