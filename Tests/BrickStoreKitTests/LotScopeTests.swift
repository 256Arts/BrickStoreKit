import Foundation
import Testing
@testable import BrickCore
@testable import BrickInventoryTools
@testable import BrickStoreKit

@Suite struct LotScopeTests {
    typealias Scope = BrickLink.LotScope

    /// Brick 2 x 4 in Black, from the catalog.
    private static let catalog: Task<(BrickLink.Item, BrickLink.Color), any Error> = Task {
        let (db, _) = try await Fixture.catalog.value
        return (try #require(db.item(typeID: "P", id: "3001")), try #require(db.color(id: 11)))
    }

    /// A resolved lot (catalog item and color), priced and stocked: nothing to fix.
    private func lot(quantity: Int = 5, price: Double = 1, status: BrickLink.Status = .include) async throws -> BrickLink.Lot {
        let (item, color) = try await Self.catalog.value
        var lot = BrickLink.Lot(item: item, color: color)
        lot.quantity = quantity
        lot.price = price
        lot.status = status
        return lot
    }

    private func attention(_ lot: BrickLink.Lot, purpose: BrickLink.InventoryPurpose = .store,
                           conflict: BrickLink.Inventory.MergeConflict? = nil) -> BrickLink.Inventory.Row.Attention {
        BrickLink.Inventory.Row(lot: lot, index: 0, base: lot, conflict: conflict).attention(purpose: purpose)
    }

    @Test func aGoodLotNeedsNoAttention() async throws {
        #expect(attention(try await lot()).isEmpty)
    }

    @Test func notInCatalog() async throws {
        var unresolved = BrickLink.Lot(reference: .unresolved(BrickLink.RawReference(itemTypeID: "P", itemID: "nonexistent")))
        unresolved.quantity = 1
        unresolved.price = 1
        #expect(attention(unresolved).contains(.notInCatalog))
        var noColor = try await lot()
        noColor.reference = .unresolved(noColor.reference.raw)
        #expect(attention(noColor) == .notInCatalog)
    }

    @Test func zeroQuantity() async throws {
        #expect(attention(try await lot(quantity: 0)) == .noQuantity)
        #expect(attention(try await lot(quantity: 0), purpose: .collection) == .noQuantity)
    }

    @Test func noPriceOnlyMattersInStores() async throws {
        #expect(attention(try await lot(price: 0)) == .noPrice)
        #expect(attention(try await lot(price: 0), purpose: .collection).isEmpty)
        #expect(attention(try await lot(price: 0), purpose: .build).isEmpty)
    }

    @Test func priceConflicts() async throws {
        var tiers = try await lot(price: 1)
        tiers.tierPrices[0] = .init(quantity: 10, price: 1.2)
        #expect(attention(tiers) == .tierPriceConflict)
        tiers.tierPrices[0].price = 0.9
        #expect(attention(tiers).isEmpty)
        #expect(attention(try await lot(), conflict: .init(fields: [.price])) == .mergeConflict)
    }

    @Test func excludedLotsNeverNeedAttention() async throws {
        #expect(attention(try await lot(quantity: 0, price: 0, status: .exclude), conflict: .init(isRemovedFromStore: true)).isEmpty)
    }

    @Test func countsAndMembership() async throws {
        var inventory = BrickLink.Inventory(lots: [try await lot(), try await lot(price: 0), try await lot(status: .exclude), try await lot()])
        inventory.lots[3].quantity = 9  // changed
        inventory.lots.append(try await lot())     // added
        let rows = inventory.rows()
        let store = Scope.Counts(rows, purpose: .store)
        #expect(store[.all] == 5)
        #expect(store[.changed] == 2)
        #expect(store[.needsAttention] == 1)
        #expect(store[.excluded] == 1)
        #expect(rows.filter { Scope.needsAttention.contains($0, purpose: .store) }.map(\.index) == [1])
        // Outside stores there's nothing to upload, and lots needn't be priced.
        let collection = Scope.Counts(rows, purpose: .collection)
        #expect(collection[.changed] == 0)
        #expect(collection[.needsAttention] == 0)
        #expect(Scope.scopes(for: .collection) == [.all, .needsAttention, .excluded])
    }
}
