import Foundation

extension BrickLink.InventoryEdit {
    /// What an edit would do, without doing it: its result, and the totals of the lots it applies to
    /// before and after.
    public struct Preview: Hashable, Sendable {
        public var result: Result
        /// Totals of the lots in scope (in `currencyCode`).
        public var before: BrickLink.Inventory.Statistics
        /// Totals of the lots in scope and any lots the edit inserts (in `newCurrencyCode`).
        public var after: BrickLink.Inventory.Statistics
        public var currencyCode: String
        public var newCurrencyCode: String
        /// The proposed lots, by id: every lot the edit changes or inserts, as it would be afterwards
        /// (shown in place of the current values while an edit is previewed).
        public var proposedLots: [BrickLink.Lot.ID: BrickLink.Lot] = [:]
        /// Lots the edit removes, e.g. merged away by a consolidation.
        public var removedLots: Set<BrickLink.Lot.ID> = []
        /// Unit prices of the lots the edit keeps but reprices; empty when it changes the currency.
        public var priceChanges: [BrickLink.PriceChange] = []

        public var isEmpty: Bool { result.isEmpty }
    }

    /// Dry-runs the edit on a copy of `inventory`. Throws like `apply(to:)` when the edit is impossible.
    ///
    /// - Parameter scope: The lots whose totals to compare; `nil` compares the whole inventory.
    public func preview(on inventory: BrickLink.Inventory, scope: Set<BrickLink.Lot.ID>? = nil) throws -> Preview {
        var edited = inventory
        let result = try edited.apply(self)
        let inserted = Set(result.insertedLots)
        let inScope = { (lot: BrickLink.Lot) in (scope?.contains(lot.id) ?? true) || inserted.contains(lot.id) }
        var preview = Preview(result: result,
                              before: .init(lots: inventory.lots.lazy.filter(inScope)),
                              after: .init(lots: edited.lots.lazy.filter(inScope)),
                              currencyCode: inventory.currencyCode,
                              newCurrencyCode: edited.currencyCode)
        guard !result.isEmpty else { return preview }
        var current = Dictionary(inventory.lots.lazy.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let comparesPrices = preview.currencyCode == preview.newCurrencyCode
        for lot in edited.lots {
            guard let old = current.removeValue(forKey: lot.id) else { preview.proposedLots[lot.id] = lot; continue }
            guard old != lot else { continue }
            preview.proposedLots[lot.id] = lot
            if comparesPrices, old.price != lot.price {
                preview.priceChanges.append(.init(id: lot.id, oldPrice: old.price, newPrice: lot.price))
            }
        }
        preview.removedLots = Set(current.keys)
        return preview
    }
}
