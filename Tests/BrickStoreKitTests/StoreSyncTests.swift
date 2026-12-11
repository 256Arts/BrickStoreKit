import Foundation
import Testing
@testable import BrickCore
@testable import BrickInventoryTools
@testable import BrickStoreKit

/// `Inventory.sync(withStore:)`: merging a fresh store download into the working copy.
struct StoreSyncTests {
    static func lot(_ itemID: String, lotID: UInt32, quantity: Int = 10, price: Double = 1) -> BrickLink.Lot {
        var lot = BrickLink.Lot(reference: .unresolved(BrickLink.RawReference(itemTypeID: "P", itemID: itemID, colorID: 11)))
        lot.lotID = lotID
        lot.quantity = quantity
        lot.price = price
        return lot
    }

    /// A store of lots A (1), B (2), C (3), D (4).
    static func working() -> BrickLink.Inventory {
        BrickLink.Inventory(lots: [lot("A", lotID: 1), lot("B", lotID: 2), lot("C", lotID: 3), lot("D", lotID: 4)])
    }

    /// The store as BrickLink has it: `working()` with `change` applied, under fresh ids.
    static func store(_ change: (inout [BrickLink.Lot]) -> Void = { _ in }) -> BrickLink.Inventory {
        var lots = working().lots.map { lot in
            var copy = lot.duplicated()
            copy.lotID = lot.lotID
            return copy
        }
        change(&lots)
        return BrickLink.Inventory(lots: lots)
    }

    @Test func uploadedChangesClear() {
        var inventory = Self.working()
        let ids = inventory.lots.map(\.id)
        inventory.lots[0].price = 2
        inventory.lots[1].quantity = 0 // remove from the store
        inventory.lots[2].markerText = "local only"
        var added = Self.lot("E", lotID: 0, quantity: 5)
        added.remarks = "bin 9"
        inventory.lots.append(added)
        #expect(inventory.changedLots.count == 2 && inventory.addedLots.count == 1)

        // BrickLink applied the update and the mass upload (new lot 5).
        let store = Self.store { lots in
            lots[0].price = 2
            lots.remove(at: 1)
            var e = Self.lot("E", lotID: 5, quantity: 5)
            e.remarks = "bin 9"
            lots.append(e)
        }
        let report = inventory.sync(withStore: store)
        #expect(report.synced == 3 && report.pending == 0)
        #expect(report.updatedFromStore == 0 && report.addedFromStore == 0 && report.removedFromStore == 0)
        #expect(inventory.changedLots.isEmpty && inventory.addedLots.isEmpty)
        #expect(inventory.lots.map(\.lotID) == [1, 3, 4, 5])
        // Identities and local-only values survive.
        #expect(inventory.lots.map(\.id) == [ids[0], ids[2], ids[3], added.id])
        #expect(inventory.lots[1].markerText == "local only")
        #expect(inventory.lots[0].price == 2)
    }

    @Test func partialUploadKeepsWhatBrickLinkLacks() {
        var inventory = Self.working()
        inventory.lots[0].price = 2
        inventory.lots[1].price = 3
        inventory.lots[3].quantity = 12
        inventory.lots.append(Self.lot("E", lotID: 0))

        // Only lot A's change landed; D's quantity went to 11 (one landed elsewhere), no new lot.
        let store = Self.store { lots in
            lots[0].price = 2
            lots[3].quantity = 11
        }
        let report = inventory.sync(withStore: store)
        #expect(report.synced == 1 && report.pending == 3 && report.conflicts == 0)
        #expect(inventory.changedLots.map(\.lotID) == [2, 4])
        #expect(inventory.addedLots.count == 1)
        // Quantities merge as changes: the pending +2 still uploads, on top of BrickLink's 11.
        #expect(inventory.differenceBase(for: inventory.lots[3]).quantity == 11)
        #expect(inventory.lots[3].quantity == 13)
    }

    @Test func storeChangesUpdateUntouchedLots() {
        var inventory = Self.working()
        inventory.lots[0].price = 2 // uploaded…
        let store = Self.store { lots in
            lots[0].price = 2
            lots[0].quantity = 7 // …while an order sold three
            lots[1].quantity = 4 // sold
            lots.remove(at: 3) // sold out
            lots.append(Self.lot("F", lotID: 6)) // listed on the website
        }
        let report = inventory.sync(withStore: store)
        #expect(report.synced == 1 && report.pending == 0)
        #expect(report.updatedFromStore == 2 && report.removedFromStore == 1 && report.addedFromStore == 1)
        #expect(report.storeChanges == 4 && report.changedOnBrickLink.count == 3)
        #expect(inventory.changedLots.isEmpty)
        #expect(inventory.lots.map(\.lotID) == [1, 2, 3, 6])
        #expect(inventory.lots.map(\.quantity) == [7, 4, 10, 10])
    }

    @Test func nothingUploaded() {
        var inventory = Self.working()
        inventory.lots[0].price = 2
        inventory.lots[1].quantity = 0
        let before = inventory.lots
        let report = inventory.sync(withStore: Self.store())
        #expect(report.synced == 0 && report.pending == 2)
        #expect(inventory.lots.map(\.id) == before.map(\.id))
        #expect(inventory.changedLots.count == 2)
    }

    @Test func remoteAndLocalChangesToDifferentFieldsBothApply() {
        var inventory = Self.working()
        let id = inventory.lots[0].id
        inventory.lots[0].price = 2
        inventory.lots[0].markerText = "check"
        let report = inventory.sync(withStore: Self.store { $0[0].quantity = 7; $0[0].remarks = "bin 4" })
        #expect(report.updatedFromStore == 1 && report.changedOnBrickLink == [id] && report.conflicts == 0)
        let lot = inventory.lots[0]
        #expect(lot.id == id && lot.price == 2 && lot.quantity == 7 && lot.remarks == "bin 4" && lot.markerText == "check")
        // Only the local edit is left to upload.
        let base = inventory.differenceBase(for: lot)
        #expect(base.price == 1 && base.quantity == 7 && base.remarks == "bin 4")
        #expect(inventory.rows()[0].differenceFields == [.price])
    }

    @Test func sameFieldConflictKeepsLocalValue() throws {
        var inventory = Self.working()
        let id = inventory.lots[0].id
        inventory.lots[0].price = 2
        let report = inventory.sync(withStore: Self.store { $0[0].price = 3 })
        #expect(report.conflicts == 1 && report.pending == 1 && report.updatedFromStore == 0)
        #expect(inventory.lots[0].price == 2)
        #expect(inventory.differenceBase(for: inventory.lots[0]).price == 3)
        let conflict = try #require(inventory.conflict(for: inventory.lots[0]))
        #expect(conflict.fields == [.price] && !conflict.isRemovedFromStore)
        #expect(inventory.rows()[0].conflict == conflict)
        #expect(inventory.conflictedLots.map(\.id) == [id])

        // Still BrickLink's 3 next time: still a conflict.
        inventory.sync(withStore: Self.store { $0[0].price = 3 })
        #expect(inventory.conflict(for: inventory.lots[0])?.fields == [.price])

        inventory.useStoreValues(for: [id])
        #expect(inventory.lots[0].price == 3)
        #expect(inventory.conflict(for: inventory.lots[0]) == nil && inventory.changedLots.isEmpty)
    }

    @Test func conflictClearsWhenEditedToBrickLinksValue() {
        var inventory = Self.working()
        inventory.lots[0].comments = "mine"
        inventory.sync(withStore: Self.store { $0[0].comments = "theirs" })
        #expect(inventory.conflict(for: inventory.lots[0]) != nil)
        inventory.lots[0].comments = "theirs"
        #expect(inventory.conflict(for: inventory.lots[0]) == nil)
        #expect(inventory.rows()[0].conflict == nil)
    }

    @Test func quantitiesMergeAsChanges() {
        var inventory = Self.working()
        inventory.lots[0].quantity = 15 // restocked 5
        inventory.lots[1].quantity = 0 // to delete
        inventory.lots[2].quantity = 4 // took 6 out
        let report = inventory.sync(withStore: Self.store {
            $0[0].quantity = 8 // 2 sold
            $0[1].quantity = 9
            $0[2].quantity = 3 // 7 sold: more than is left after taking 6 out
        })
        #expect(report.conflicts == 0)
        #expect(inventory.lots.prefix(3).map(\.quantity) == [13, 0, 0])
        #expect(inventory.lots.prefix(3).map { inventory.differenceBase(for: $0).quantity } == [8, 9, 3])
    }

    @Test func editedLotRemovedOnBrickLinkIsFlaggedNotDeleted() throws {
        var inventory = Self.working()
        let id = inventory.lots[3].id
        inventory.lots[3].price = 5
        let report = inventory.sync(withStore: Self.store { $0.remove(at: 3) })
        #expect(report.conflicts == 1 && report.removedFromStore == 0)
        #expect(inventory.lots.map(\.id).contains(id))
        let lot = try #require(inventory.lots.first { $0.id == id })
        #expect(inventory.conflict(for: lot)?.isRemovedFromStore == true)

        inventory.keepAsNewLots([id])
        #expect(inventory.addedLots.map(\.id) == [id] && inventory.addedLots[0].lotID == 0)
        #expect(inventory.conflictedLots.isEmpty)
    }

    @Test func hasChanges() {
        var inventory = Self.working()
        #expect(!inventory.hasChanges)
        inventory.lots[0].markerText = "local only"
        #expect(!inventory.hasChanges)
        inventory.lots.remove(at: 1)
        #expect(inventory.hasChanges)
        inventory = Self.working()
        inventory.lots.append(Self.lot("E", lotID: 0))
        #expect(inventory.hasChanges)
        inventory = Self.working()
        inventory.lots[2].quantity = 1
        #expect(inventory.hasChanges)
    }

    @Test func addedLotsUpload() {
        var inventory = Self.working()
        inventory.lots.append(Self.lot("E", lotID: 0))
        var excluded = Self.lot("G", lotID: 0)
        excluded.status = .exclude
        inventory.lots.append(excluded)
        let upload = inventory.addedLotsUpload(catalog: nil)
        #expect(upload.page == BrickLink.WebPage.inventoryUpload)
        // Incomplete (unresolved) lots can't be uploaded.
        #expect(!upload.xml.contains("<ITEM>"))
    }

    /// A catalog update at launch replaces the catalog: the working copy's lots, resolved against the
    /// old one, must still match a store download resolved against the new one.
    @Test func reloadedCatalogChangesNothing() async throws {
        let (db, url) = try await Fixture.catalog.value
        let newer = try BrickLink.Catalog(contentsOf: url)
        let xml = try accountFixture("store.xml")
        var inventory = try BrickLink.importXML(xml, source: .store, catalog: db).inventory
        let report = inventory.sync(withStore: try BrickLink.importXML(xml, source: .store, catalog: newer).inventory)
        #expect(inventory.changedLots.isEmpty && report.pending == 0 && !inventory.hasChanges)
    }
}
