import Foundation
import Testing
@testable import BrickCore
@testable import BrickInventoryTools
@testable import BrickStoreKit

@Suite struct CatalogSearchTermTests {
    private func terms(_ text: String) -> [String] {
        BrickLink.CatalogIndex.parseTerms(text).map { ($0.negated ? "-" : "") + String(decoding: $0.text, as: UTF8.self) }
    }

    @Test func parsesTermsLikeBrickStore() {
        #expect(terms("Brick  2 x 4") == ["brick", "2", "x", "4"])
        #expect(terms("brick -modified") == ["brick", "-modified"])
        #expect(terms("\"2 x 4\" brick") == ["2 x 4", "brick"])
        #expect(terms("-\"with stud\" plate") == ["-with stud", "plate"])
        #expect(terms("\"unterminated phrase") == ["unterminated phrase"])
        #expect(terms("- \" x") == ["-", "\"", "x"]) // single characters are literal
        #expect(terms("Crème") == ["creme"])
    }

    @Test func naturalOrder() {
        func less(_ a: String, _ b: String) -> Bool {
            Array(a.utf8).withUnsafeBufferPointer { pa in
                Array(b.utf8).withUnsafeBufferPointer { pb in
                    naturalCompare((pa.baseAddress ?? UnsafePointer(bitPattern: 1)!, pa.count),
                                   (pb.baseAddress ?? UnsafePointer(bitPattern: 1)!, pb.count)) < 0
                }
            }
        }
        #expect(less("2", "10"))
        #expect(less("3001", "3001a"))
        #expect(less("3001a", "3002"))
        #expect(less("3001", "30010"))
        #expect(less("sw0001", "sw0010"))
        #expect(less("a", "b"))
        #expect(!less("10", "2"))
        #expect(!less("x", "x"))
    }

    @Test func colorsSortByHue() {
        let red = BrickLink.RGBA(red: 255, green: 0, blue: 0, alpha: 255)
        let blue = BrickLink.RGBA(red: 0, green: 0, blue: 255, alpha: 255)
        func color(_ id: UInt32, _ name: String, _ rgb: BrickLink.RGBA?, popularity: Float = 0) -> BrickLink.Color {
            .init(index: Int(id), id: id, name: name, rgb: rgb, type: .solid, ldrawID: 0, ldrawColor: nil, ldrawEdgeColor: nil,
                  luminance: 0, particleMinSize: 0, particleMaxSize: 0, particleFraction: 0, particleVFraction: 0,
                  particleColor: nil, popularity: popularity)
        }
        let colors = [color(1, "Blue", blue, popularity: 0.5), color(2, "Red", red), color(3, "Gray", .init(red: 9, green: 9, blue: 9, alpha: 255), popularity: 0.9)]
        #expect(colors.sorted(by: .hue).map(\.name) == ["Gray", "Red", "Blue"])
        #expect(colors.sorted(by: .name).map(\.name) == ["Blue", "Gray", "Red"])
        #expect(colors.sorted(by: .popularity).map(\.name) == ["Gray", "Blue", "Red"])
    }
}

@Suite struct RealCatalogSearchTests {
    static let index: Task<BrickLink.CatalogIndex, any Error> = Task {
        let (db, _) = try await Fixture.catalog.value
        let clock = ContinuousClock()
        var index: BrickLink.CatalogIndex?
        let elapsed = clock.measure { index = BrickLink.CatalogIndex(catalog: db) }
        print("Built catalog index in \(elapsed): \(index!.text.count / 1024) KB text, \(index!.pccs.count) PCCs")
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
        #expect(years == years.sorted(by: >))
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
        let (code, packed) = try #require(index.pccs.first)
        let result = try #require(index.search(.init(text: String(code))))
        let item = index.catalog.items[Int(packed >> 12)]
        #expect(result.items.first == item)
        #expect(result.pccColorIndexes[item.index] == Int(packed & 0xfff))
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
        try inventory.apply(.changeItem(plate, lots: ids))
        #expect(inventory.lots[0].item == plate && inventory.lots[0].color == red)
        try inventory.apply(.changeItem(set, lots: ids))
        #expect(inventory.lots[0].color?.id == 0)
        try inventory.apply(.changeItem(brick, lots: ids))
        #expect(inventory.lots[0].color != nil && inventory.lots[0].color?.id != 0)
        #expect(BrickLink.InventoryEdit.changeItem(brick, lots: ids).actionName == "Change Item")
    }
}
