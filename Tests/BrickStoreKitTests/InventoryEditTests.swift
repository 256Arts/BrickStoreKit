import Foundation
import Testing
@testable import BrickCore
@testable import BrickInventoryTools
@testable import BrickStoreKit

private typealias Edit = BrickLink.InventoryEdit

private func lot(_ db: BrickLink.Catalog, _ type: Character, _ id: String, color: UInt32 = 0, quantity: Int = 1,
                 price: Double = 0, condition: BrickLink.Condition = .new) throws -> BrickLink.Lot {
    let item: BrickLink.Item = try #require(db.item(typeID: type, id: id))
    let color: BrickLink.Color = try #require(db.color(id: color))
    var lot = BrickLink.Lot(item: item, color: color)
    lot.quantity = quantity
    lot.price = price
    lot.condition = condition
    return lot
}

private func near(_ a: Double, _ b: Double) -> Bool { abs(a - b) < 1e-9 }

// MARK: - With the catalog

@Suite struct InventoryCatalogEditTests {
    @Test func consolidate() async throws {
        let (db, _) = try await Fixture.catalog.value
        var a = try lot(db, "P", "3001", color: 5, quantity: 2, price: 1)
        a.remarks = "A"
        var b = try lot(db, "P", "3001", color: 5, quantity: 6, price: 2)
        b.remarks = "B"
        let used = try lot(db, "P", "3001", color: 5, quantity: 1, condition: .used)
        let c = try lot(db, "P", "3001", color: 5, quantity: 1, price: 3)
        let other = try lot(db, "P", "3001", color: 11, quantity: 1)
        let base = BrickLink.Inventory(lots: [a, b, used, c, other])
        let order = base.lots.map(\.id)

        #expect(base.consolidationGroups(order) == [[a.id, b.id, c.id]])

        // The preview proposes the surviving lot and removes the merged ones.
        let preview = try Edit.consolidate(lots: order, into: .firstGiven, policy: .init()).preview(on: base)
        #expect(preview.proposedLots.keys.sorted() == [a.id] && preview.proposedLots[a.id]?.quantity == 9)
        #expect(preview.removedLots == [b.id, c.id])

        var inventory = base
        let modes = BrickLink.MergePolicy([.price: .average, .remarks: .combine])
        var result = try inventory.apply(.consolidate(lots: order, into: .firstGiven, policy: modes))
        #expect(result.changedLots == 3)
        #expect(inventory.lots.map(\.id) == [a.id, used.id, other.id])
        #expect(inventory.lots[0].quantity == 9)
        // (1×2 + 2×6) / 8 = 1.75, then (1.75×8 + 3×1) / 9
        #expect(near(inventory.lots[0].price, (1.75 * 8 + 3) / 9))
        #expect(inventory.lots[0].remarks == "A, B")

        inventory = base
        try inventory.apply(.consolidate(lots: order, into: .latestInInventory, policy: .init(), keepEmptyLots: true))
        #expect(inventory.lots.count == 5)
        #expect(inventory.lots.map(\.quantity) == [0, 0, 1, 9, 1])

        inventory = base
        result = try inventory.apply(.consolidate(lots: order, into: .picked(lots: [used.id]), policy: .init()))
        #expect(result.isEmpty) // no group member chosen: skipped
    }

    @Test func addConsolidatingCopyAndSubtract() async throws {
        let (db, _) = try await Fixture.catalog.value
        let red = try lot(db, "P", "3001", color: 5, quantity: 2)
        var inventory = BrickLink.Inventory(lots: [red])

        var incoming = try lot(db, "P", "3001", color: 5, quantity: 3, price: 0.5)
        incoming.remarks = "new"
        let blue = try lot(db, "P", "3001", color: 7, quantity: 1)
        let result = try inventory.apply(.add(lots: [incoming, blue], consolidatingWith: BrickLink.MergePolicy(everyField: .replace)))
        #expect(result.changedLots == 2 && result.insertedLots.count == 1)
        #expect(inventory.lots.count == 2)
        #expect(inventory.lots[0].quantity == 5 && inventory.lots[0].price == 0.5 && inventory.lots[0].remarks == "new")

        var source = red.duplicated() // from another inventory
        source.remarks = "Bin 7"
        try inventory.apply(.copyFields(from: [source], policy: .init([.remarks: .replace])))
        #expect(inventory.lots[0].remarks == "Bin 7")

        // 7 red: 5 available, the rest goes negative on the last match; black isn't there at all.
        let subtract = [try lot(db, "P", "3001", color: 5, quantity: 7), try lot(db, "P", "3001", color: 11, quantity: 2)]
        let sub = try inventory.apply(.subtract(lots: subtract))
        #expect(inventory.lots[0].quantity == -2)
        #expect(sub.insertedLots.count == 1)
        #expect(inventory.lots.last?.quantity == -2 && inventory.lots.last?.color?.id == 11)
    }

    @Test func partOut() async throws {
        let (db, _) = try await Fixture.catalog.value
        let set = try #require(db.item(typeID: "S", id: "6020-1")) // Magic Shop, has minifigs
        #expect(set.partOutInclusions.isSuperset(of: [.minifigures, .instructions, .box]))

        let plain = set.partOut(options: .init(quantity: 2))
        #expect(plain.contains { $0.item?.itemTypeID == "M" })
        #expect(plain.allSatisfy { $0.quantity > 0 && $0.quantity % 2 == 0 })
        // Equal parts are merged into one lot.
        #expect(Set(plain.map { [$0.item!.index, $0.color?.index ?? -1, $0.status == .extra ? 1 : 0] }).count == plain.count)

        let deep = set.partOut(options: .init(inclusions: [.minifigures]))
        #expect(!deep.contains { $0.item?.itemTypeID == "M" })
        #expect(deep.reduce(0) { $0 + $1.quantity } > plain.reduce(0) { $0 + $1.quantity } / 2)

        var setLot = try lot(db, "S", "6020-1", quantity: 1, condition: .used)
        setLot.status = .exclude
        let brick = try lot(db, "P", "3001", color: 5)
        var inventory = BrickLink.Inventory(lots: [setLot, brick])
        let result = try inventory.apply(.partOut(lots: [setLot.id, brick.id], options: .init()))
        #expect(result.changedLots == 1 + result.insertedLots.count && result.skippedLots == 1)
        #expect(inventory.lots.last?.id == brick.id)
        #expect(inventory.lots.count == plain.count + 1)
        #expect(inventory.lots.dropLast().allSatisfy { $0.status == .exclude || $0.status == .extra })
        #expect(inventory.lots.dropLast().contains { $0.condition == .used })
        #expect(result.insertedLots == inventory.lots.dropLast().map(\.id))
    }

    /// Counts from BrickLink's catalog pages (Dec 2026): 6020-1 Magic Shop "consists of 41 parts, 1 minifigure"
    /// (plus two extra pieces in its inventory), cas249 Majisto "6 parts".
    @Test func partOutMatchesBrickLinkInventories() async throws {
        let (db, _) = try await Fixture.catalog.value
        func count(_ lots: [BrickLink.Lot], _ type: Character, extra: Bool = false) -> Int {
            lots.filter { $0.itemTypeID == type && ($0.status == .extra) == extra }.reduce(0) { $0 + $1.quantity }
        }
        let shop = try #require(db.item(typeID: "S", id: "6020-1"))
        let plain = shop.partOut(options: .init())
        #expect(count(plain, "P") == 41 && count(plain, "M") == 1 && count(plain, "P", extra: true) == 2)

        let wizard = try #require(db.item(typeID: "M", id: "cas249"))
        #expect(count(wizard.partOut(options: .init()), "P") == 6)

        let deep = shop.partOut(options: .init(inclusions: [.minifigures, .instructions, .box]))
        #expect(count(deep, "P") == 41 + 6 && count(deep, "M") == 0)
        #expect(count(deep, "I") == 1 && count(deep, "O") == 1)
    }
}

// MARK: - Undo

@MainActor @Suite struct InventoryEditUndoTests {
    @Test func changeCurrencyWithRates() async throws {
        let folder = try TemporaryFolder()
        let url = folder.url.appending(path: "edited.bsx")
        try fixture("edited.bsx").write(to: url)
        let document = InventoryDocument(id: .library("edited.bsx"), fileURL: url)
        document.autosaveDelay = nil
        await document.load(catalog: nil)
        let price = try #require(document.inventory.lots.first?.price)

        let empty = ExchangeRateStore(snapshot: ExchangeRateSnapshot(base: "USD", rates: [:], date: .now))
        #expect(throws: BrickLink.InventoryEditError.self) { try document.changeCurrency(to: "EUR", exchangeRates: empty) }
        let rates = ExchangeRateStore(snapshot: ExchangeRateSnapshot(base: "USD", rates: ["EUR": 0.5], date: .now))
        #expect(document.inventory.currencyCode == "USD")
        try document.changeCurrency(to: "EUR", exchangeRates: rates)
        #expect(document.inventory.currencyCode == "EUR")
        #expect(near(document.inventory.lots[0].price, price * 0.5))
        document.undo()
        #expect(document.inventory.currencyCode == "USD")
        #expect(document.inventory.lots[0].price == price)
    }
}
