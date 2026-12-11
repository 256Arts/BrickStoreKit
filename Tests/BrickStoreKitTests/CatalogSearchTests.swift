import Foundation
import Testing
@testable import BrickCore
@testable import BrickInventoryTools
@testable import BrickStoreKit

@Suite struct RealCatalogSearchTests {
    static let index: Task<BrickLink.CatalogIndex, any Error> = Task {
        let (db, _) = try await Fixture.catalog.value
        let clock = ContinuousClock()
        var index: BrickLink.CatalogIndex?
        let elapsed = clock.measure { index = BrickLink.CatalogIndex(catalog: db) }
        print("Built catalog index in \(elapsed)")
        return index!
    }

    private func search(_ query: BrickLink.ItemQuery) async throws -> [BrickLink.Item] {
        try #require(try await Self.index.value.search(query)).items
    }

    @Test func exactIDFirst() async throws {
        let items = try await search(.init(text: "3001"))
        #expect(items.first?.itemTypeAndID == "P3001")
        #expect(items.count > 10) // 3001pb…, 30010, sets…
    }

    @Test func termsAndFilters() async throws {
        let index = try await Self.index.value
        let db = index.catalog
        let parts = try #require(db.itemType(id: "P")).index
        let brick = try #require(db.category(id: 5)).index

        let bricks = try await search(.init(text: "brick 2 x 4", itemTypeIndex: parts, categoryIndex: brick))
        #expect(bricks.contains { $0.id == "3001" })
        #expect(bricks.allSatisfy { $0.itemTypeIndex == parts && $0.categoryIndexes.contains(UInt16(brick)) })
        #expect(bricks.allSatisfy { $0.name.lowercased().contains("brick") })

        let phrase = try await search(.init(text: "\"Brick 2 x 4\"", itemTypeIndex: parts))
        #expect(phrase.allSatisfy { $0.name.contains("Brick 2 x 4") || $0.alternateIDs.contains("Brick 2 x 4") })
        let excluded = try await search(.init(text: "\"Brick 2 x 4\" -pattern", itemTypeIndex: parts))
        #expect(excluded.count < phrase.count)
        #expect(!excluded.contains { $0.name.lowercased().contains("pattern") })

        let black = try #require(db.color(id: 11)).index
        let inBlack = try await search(.init(text: "brick 2 x 4", itemTypeIndex: parts, categoryIndex: brick, colorIndex: black))
        #expect(inBlack.allSatisfy { $0.knownColorIndexes.contains(UInt16(black)) })
        #expect(inBlack.contains { $0.id == "3001" })

        let sets = try await search(.init(text: "millennium falcon", itemTypeIndex: try #require(db.itemType(id: "S")).index,
                                          requiresInventory: true, order: .yearReleased))
        #expect(!sets.isEmpty && sets.allSatisfy(\.hasInventory))
        let years = sets.compactMap(\.yearReleased)
        #expect(years == years.sorted()) // oldest first
    }

    @Test func filtersByYearRange() async throws {
        let sets = try await Self.index.value.catalog.itemType(id: "S")!.index
        let items = try await search(.init(itemTypeIndex: sets, minYear: 2000, maxYear: 2005))
        #expect(!items.isEmpty)
        #expect(items.allSatisfy { ($0.yearReleased ?? 0) >= 2000 && ($0.yearLastProduced ?? 9999) <= 2005 })
        let from2010 = try await search(.init(itemTypeIndex: sets, minYear: 2010))
        #expect(!from2010.isEmpty && from2010.allSatisfy { ($0.yearReleased ?? 0) >= 2010 })
        let impossible = try await search(.init(itemTypeIndex: sets, minYear: 2005, maxYear: 2000))
        #expect(impossible.isEmpty)
    }

    @Test func sortsNaturallyByIDAndName() async throws {
        let db = try await Self.index.value.catalog
        let brick = try #require(db.category(id: 5)).index
        let byID = try await search(.init(categoryIndex: brick))
        let ids = byID.map(\.id)
        let i3001 = try #require(ids.firstIndex(of: "3001")), i30010 = ids.firstIndex(of: "30010")
        if let i30010 { #expect(i3001 < i30010) }
        if let i3002 = ids.firstIndex(of: "3002") { #expect(i3001 < i3002) }
        let byName = try await search(.init(categoryIndex: brick, order: .name)).map(\.name)
        #expect(byName.first.map { $0 <= byName.last! } == true)
    }

    @Test func partColorCodesFindItemsInTheirColor() async throws {
        let index = try await Self.index.value
        let item = try #require(index.catalog.items.first { !$0.pccs.isEmpty })
        let pcc = try #require(item.pccs.first)
        let code = pcc.code
        let result = try #require(index.search(.init(text: String(code))))
        #expect(result.items.contains(item))
        #expect(result.pccColorIndexes[item.index] == pcc.colorIndex)
        #expect(index.partColorCode(code)?.item == item)
    }

    @Test func wholeCatalogSearchIsFast() async throws {
        let index = try await Self.index.value
        let clock = ContinuousClock()
        var count = 0
        let elapsed = clock.measure { count = index.search(.init(text: "plate"))?.items.count ?? 0 }
        print("Searched \(index.catalog.items.count) items for \"plate\" in \(elapsed): \(count) matches")
        #expect(count > 1000)
        #if !DEBUG
        #expect(elapsed < .milliseconds(100))
        #endif
    }

    @Test func changeItemKeepsOrFixesColors() async throws {
        let db = try await Self.index.value.catalog
        let brick = try #require(db.item(typeID: "P", id: "3001")), plate = try #require(db.item(typeID: "P", id: "3020"))
        let set = try #require(db.items.first { $0.itemTypeID == "S" })
        let red = try #require(db.color(id: 5))
        var inventory = BrickLink.Inventory(lots: [BrickLink.Lot(item: brick, color: red)])
        let ids = Set(inventory.lots.map(\.id))
        try inventory.apply(.set(values: [.item(to: plate)], lots: ids))
        #expect(inventory.lots[0].item == plate && inventory.lots[0].color == red)
        try inventory.apply(.set(values: [.item(to: set)], lots: ids))
        #expect(inventory.lots[0].color?.id == 0)
        try inventory.apply(.set(values: [.item(to: brick)], lots: ids))
        #expect(inventory.lots[0].color != nil && inventory.lots[0].color?.id != 0)
    }
}
