import Foundation

extension BrickLink.Inventory {
    /// A lot as the table shows it: with its position in the inventory and its difference base.
    public struct Row: Identifiable, Sendable {
        public var lot: BrickLink.Lot
        /// Position in `Inventory.lots` (the Index column).
        public var index: Int
        /// The lot's difference base; `nil` if it was added since.
        public var base: BrickLink.Lot?
        /// What a merge with the store couldn't settle (`Inventory.conflict(for:)`).
        public var conflict: MergeConflict?

        public var id: BrickLink.Lot.ID { lot.id }

        public init(lot: BrickLink.Lot, index: Int, base: BrickLink.Lot?, conflict: MergeConflict? = nil) {
            self.lot = lot
            self.index = index
            self.base = base
            self.conflict = conflict
        }

        /// Store-relevant values differ from the difference base (see `Inventory.isChanged`).
        public var isChanged: Bool { base.map { BrickLink.Inventory.isChanged(lot, base: $0) } ?? false }
    }

    /// The lots matching `filters`, in inventory order.
    /// Stops early (returning a partial result) when the calling task is cancelled.
    public func rows(matching filters: [BrickLink.Filter] = []) -> [Row] {
        let matcher = BrickLink.Filter.Matcher(filters)
        var result: [Row] = []
        for (index, lot) in lots.enumerated() {
            if index % 64 == 0, Task.isCancelled { break }
            let row = self.row(lot, at: index)
            if matcher.matches(row) { result.append(row) }
        }
        return result
    }

    /// The row of the lot at `index` in `lots`.
    public func row(at index: Int) -> Row { row(lots[index], at: index) }

    private func row(_ lot: BrickLink.Lot, at index: Int) -> Row {
        Row(lot: lot, index: index, base: differenceBase[lot.id], conflict: conflicts.isEmpty ? nil : conflict(for: lot))
    }

    /// Lots, items, value, weight, errors and differences of some rows (`DocumentStatistics`).
    public struct Statistics: Hashable, Sendable {
        public var lots = 0
        public var items = 0
        public var value = 0.0
        /// The value with tier prices and sales applied.
        public var minValue = 0.0
        public var cost = 0.0
        /// Grams; a lower bound when `isWeightMissing`.
        public var weight = 0.0
        /// Some lots have no weight.
        public var isWeightMissing = false
        /// Number of fields with errors (see `Lot.errorFields`), summed over all lots.
        public var errors = 0
        /// Number of fields changed since the difference base, summed over all lots.
        public var differences = 0
        public var incomplete = 0

        /// - Parameters:
        ///   - ignoreExcluded: Skip `.exclude` lots (as every export does).
        ///   - ignorePriceAndQuantityErrors: Only count item and color errors (BrickLink update
        ///     uploads may zero quantities and prices).
        public init(_ rows: some Sequence<Row>, ignoreExcluded: Bool = true, ignorePriceAndQuantityErrors: Bool = false) {
            for row in rows {
                let lot = row.lot
                guard !(ignoreExcluded && lot.status == .exclude) else { continue }
                add(lot)
                var errorFields = lot.errorFields
                if ignorePriceAndQuantityErrors { errorFields.formIntersection([.itemID, .color]) }
                errors += errorFields.count
                differences += row.differenceFields.count
            }
        }

        /// Statistics of lots without difference bases (`differences` stays 0).
        public init(lots: some Sequence<BrickLink.Lot>, ignoreExcluded: Bool = true) {
            self.init(lots.enumerated().map { Row(lot: $1, index: $0, base: nil) }, ignoreExcluded: ignoreExcluded)
        }

        private mutating func add(_ lot: BrickLink.Lot) {
            lots += 1
            let quantity = Double(lot.quantity)
            value += quantity * lot.price
            cost += quantity * lot.cost
            var price = lot.price
            for tier in lot.tierPrices where tier.quantity != 0 && tier.price != 0 {
                price = tier.price
            }
            minValue += quantity * price * (1 - Double(lot.sale) / 100)
            items += lot.quantity
            if lot.totalWeight > 0 { weight += lot.totalWeight } else { isWeightMissing = true }
            if lot.isIncomplete { incomplete += 1 }
        }
    }

    /// Statistics of the whole inventory.
    public var statistics: Statistics { Statistics(rows()) }
}

extension BrickLink {
    /// Sorts table rows by one field (a `Table` column's `sortUsing:`).
    public struct LotComparator: SortComparator, Hashable, Sendable {
        public var field: LotField
        public var order: SortOrder

        public init(_ field: LotField, order: SortOrder = .forward) {
            self.field = field
            self.order = order
        }

        public func compare(_ lhs: Inventory.Row, _ rhs: Inventory.Row) -> ComparisonResult {
            let result = field.compare(lhs, rhs)
            return order == .forward ? result : result.reversed
        }
    }
}

extension ComparisonResult {
    var reversed: ComparisonResult {
        switch self {
        case .orderedAscending: .orderedDescending
        case .orderedDescending: .orderedAscending
        case .orderedSame: .orderedSame
        }
    }
}
