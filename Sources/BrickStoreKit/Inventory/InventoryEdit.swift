import Foundation

extension BrickLink {
    /// A typed value for one lot property, so App Intents and MCP can edit lots without key paths.
    public enum LotValue: Hashable, Sendable {
        case item(Item)
        case color(Color)
        case status(Status)
        case condition(Condition)
        case subCondition(SubCondition)
        case quantity(Int)
        case bulkQuantity(Int)
        case price(Double)
        case cost(Double)
        case sale(Int)
        /// Tier 0...2.
        case tierPrice(Int, TierPrice)
        case comments(String)
        case remarks(String)
        case reserved(String)
        case retain(Bool)
        case stockroom(Stockroom)
        case markerText(String)
        case markerColor(RGBA?)
        /// Grams per unit; 0 = catalog weight.
        case weight(Double)
        case lotID(UInt32)

        public func apply(to lot: inout Lot) {
            switch self {
            case let .item(v): lot.item = v
            case let .color(v): lot.color = v
            case let .status(v): lot.status = v
            case let .condition(v): lot.condition = v
            case let .subCondition(v): lot.subCondition = v
            case let .quantity(v): lot.quantity = v
            case let .bulkQuantity(v): lot.bulkQuantity = v
            case let .price(v): lot.price = max(0, finite(v))
            case let .cost(v): lot.cost = max(0, finite(v))
            case let .sale(v): lot.sale = v
            case let .tierPrice(i, v) where (0 ..< 3).contains(i):
                lot.tierPrices[i] = TierPrice(quantity: max(0, v.quantity), price: max(0, finite(v.price)))
            case .tierPrice: break
            case let .comments(v): lot.comments = v
            case let .remarks(v): lot.remarks = v
            case let .reserved(v): lot.reserved = v
            case let .retain(v): lot.retain = v
            case let .stockroom(v): lot.stockroom = v
            case let .markerText(v): lot.markerText = v
            case let .markerColor(v): lot.markerColor = v
            case let .weight(v): lot.customWeight = finite(v)
            case let .lotID(v): lot.lotID = v
            }
        }

        /// The column this value belongs to (for action names).
        public var field: LotField {
            switch self {
            case .item: .itemID
            case .color: .color
            case .status: .status
            case .condition, .subCondition: .condition
            case .quantity: .quantity
            case .bulkQuantity: .bulk
            case .price: .price
            case .cost: .cost
            case .sale: .sale
            case let .tierPrice(i, _): [.tierP1, .tierP2, .tierP3][min(max(i, 0), 2)]
            case .comments: .comments
            case .remarks: .remarks
            case .reserved: .reserved
            case .retain: .retain
            case .stockroom: .stockroom
            case .markerText, .markerColor: .marker
            case .weight: .weight
            case .lotID: .lotID
            }
        }
    }

    /// A fixed amount or a percentage, for "Increase/Decrease Prices" and costs.
    public enum Adjustment: Hashable, Sendable {
        case fixed(Double)
        case percent(Double)

        public func applied(to value: Double) -> Double {
            switch self {
            case let .fixed(amount): value + amount
            case let .percent(percent): value * (1 + percent / 100)
            }
        }

        var isZero: Bool {
            switch self {
            case let .fixed(v), let .percent(v): v == 0 || !v.isFinite
            }
        }
    }

    /// Which lot of each group of mergeable lots survives a consolidation.
    public enum ConsolidationDestination: Hashable, Sendable {
        /// The first lot of the group in the order given (pass the table's sort order for
        /// "topmost lot in sort order").
        case first
        case last
        case lowestIndex
        case highestIndex
        /// The group member with the most items (the first of equals in the order given).
        case highestQuantity
        /// The group member in this set; groups without one are skipped (the consolidate sheet's
        /// individual choices).
        case chosen(Set<Lot.ID>)
    }

    /// One undoable edit of an inventory: the shared operation layer behind the app's commands,
    /// App Intents and the MCP server (`Document`'s edit actions). Lots are addressed by id; ids
    /// that aren't in the inventory are ignored.
    ///
    /// Apply it with `InventoryDocument.apply(_:)` for undo, or `Inventory.apply(_:)` directly.
    public enum InventoryEdit: Sendable {
        /// Sets one or more values on every lot.
        case set([LotValue], lots: Set<Lot.ID>)
        /// Any per-lot change (`change` gets the lot and its difference base), for UI conveniences such
        /// as key-path bindings. Prefer the typed cases where one fits; App Intents and MCP need them.
        case update(Set<Lot.ID>, actionName: String, change: @Sendable (inout Lot, Lot?) -> Void)
        /// Sets a numeric table column (Diff columns are relative to the difference base).
        case setNumber(LotField, Double, lots: Set<Lot.ID>)
        /// Sets a text table column.
        case setText(LotField, String, lots: Set<Lot.ID>)
        /// Adds `text` as tags to the comments or remarks (`addRemarks` / `addComments`).
        case addTags(LotField, String, lots: Set<Lot.ID>)
        /// Removes whole-word `text` from the comments or remarks.
        case removeTags(LotField, String, lots: Set<Lot.ID>)
        /// Changes the lots' item, keeping their colors where the new item has colors
        /// (`Item.lotColor(preferring:)`): "Change Item" in the catalog browser.
        case changeItem(Item, lots: Set<Lot.ID>)

        /// Appends lots, or with merge modes, consolidates each into the last existing lot it can be
        /// merged with (`AddLotMode::ConsolidateWithExisting`). Added lots get today's date.
        case add([Lot], consolidatingWith: FieldMergeModes? = nil)
        /// Inserts lots right after the lot `after` (or at the start if `nil`).
        case insert([Lot], after: Lot.ID?)
        case remove(Set<Lot.ID>)
        /// Inserts a copy after each lot.
        case duplicate(Set<Lot.ID>)

        /// Merges lots of the same item, color and condition into one per group, adding up
        /// quantities. Pass `lots` in display order for `.first`/`.last`.
        case consolidate([Lot.ID], into: ConsolidationDestination, modes: FieldMergeModes, keepEmptyLots: Bool = false)
        /// Merges fields from `source` lots into every matching lot (`copyFields`, upstream's
        /// "Copy Remarks"/"Merge" from another document). `lots: nil` = all lots.
        case copyFields(from: [Lot], modes: FieldMergeModes, lots: Set<Lot.ID>? = nil)
        /// Subtracts the quantities of `lots` from matching lots; what's left over becomes negative lots.
        case subtract([Lot])
        /// Replaces each lot by its parts, in place (only lots whose item has an inventory). The
        /// lot's quantity, condition and status are used; `options` supplies the rest.
        case partOut(Set<Lot.ID>, options: PartOutOptions)

        /// Sets each lot to its price in `prices` (the pricing strategy's suggestions); lots without one are skipped.
        case applySuggestedPrices(Set<Lot.ID>, prices: [Lot.ID: Double])
        case adjustPrices(Set<Lot.ID>, by: Adjustment, includingTierPrices: Bool = false)
        /// Rounds to cents.
        case roundPrices(Set<Lot.ID>)
        /// Tier prices as percentages off the price; 0 leaves a tier alone (`setRelativeTierPrices`).
        case setTierPricesRelative(Set<Lot.ID>, percentOff: [Double])
        case adjustCosts(Set<Lot.ID>, by: Adjustment)
        case roundCosts(Set<Lot.ID>)
        /// Distributes `amount` over the lots' unit costs, proportional to price or weight.
        case spreadCost(Set<Lot.ID>, amount: Double, byWeight: Bool = false)
        case multiplyQuantities(Set<Lot.ID>, by: Int)
        /// Fails unless every quantity is divisible.
        case divideQuantities(Set<Lot.ID>, by: Int)

        /// Converts every price and cost with `rate` (old → new currency) and sets the currency code.
        case changeCurrency(to: String, rate: Double)
        /// Makes the lots' current values their difference base (all lots if `nil`).
        case resetDifferenceBase(Set<Lot.ID>? = nil)
    }

    public enum InventoryEditError: LocalizedError, Hashable, Sendable {
        case quantitiesNotDivisible(lots: Int, divisor: Int)
        case quantitiesTooLarge(lots: Int, factor: Int)
        case invalidExchangeRate(String)

        public var errorDescription: String? {
            switch self {
            case let .quantitiesNotDivisible(lots, divisor):
                String(localized: "The quantities of \(lots) lots are not divisible by \(divisor) without remainder. Nothing has been changed.")
            case let .quantitiesTooLarge(lots, factor):
                String(localized: "The quantities of \(lots) lots would exceed the maximum quantity (\(InventoryEdit.maxQuantity.formatted())) when multiplied by \(factor). Nothing has been changed.")
            case let .invalidExchangeRate(code):
                String(localized: "No exchange rate is available for \(code).")
            }
        }
    }
}

extension BrickLink.InventoryEdit {
    public static let maxQuantity = 9_999_999

    /// What an edit did.
    public struct Result: Hashable, Sendable {
        /// Lots changed, added, removed or merged.
        public var changedLots = 0
        /// Lots the edit couldn't apply to (e.g. no price guide, nothing to part out).
        public var skippedLots = 0
        /// New lots, in inventory order (select them after duplicating or parting out).
        public var insertedLots: [BrickLink.Lot.ID] = []
        /// Something other than lots changed (currency, difference base).
        public var changedInventory = false

        public var isEmpty: Bool { changedLots == 0 && insertedLots.isEmpty && !changedInventory }
    }

    /// The undo/redo menu title ("Undo <actionName>").
    public var actionName: String {
        switch self {
        case let .set(values, _):
            let fields = Set(values.map(\.field))
            return fields.count == 1 ? String(localized: "Edit \(fields.first!.title)") : String(localized: "Edit Lots")
        case let .update(_, name, _): return name
        case let .setNumber(field, _, _), let .setText(field, _, _):
            return String(localized: "Edit \(field.title)")
        case let .addTags(field, _, _): return String(localized: "Add to \(field.title)")
        case let .removeTags(field, _, _): return String(localized: "Remove from \(field.title)")
        case .changeItem: return String(localized: "Change Item")
        case let .add(lots, modes): return modes == nil ? Self.count(lots.count, one: "Add Lot", many: "Add Lots") : String(localized: "Add and Consolidate Lots")
        case let .insert(lots, _): return Self.count(lots.count, one: "Add Lot", many: "Add Lots")
        case let .remove(ids): return Self.count(ids.count, one: "Delete Lot", many: "Delete Lots")
        case let .duplicate(ids): return Self.count(ids.count, one: "Duplicate Lot", many: "Duplicate Lots")
        case .consolidate: return String(localized: "Consolidate Lots")
        case .copyFields: return String(localized: "Copy Fields")
        case .subtract: return String(localized: "Subtract Items")
        case .partOut: return String(localized: "Part Out")
        case .applySuggestedPrices: return String(localized: "Apply Suggested Prices")
        case .adjustPrices: return String(localized: "Adjust Prices")
        case .roundPrices: return String(localized: "Round Prices")
        case .setTierPricesRelative: return String(localized: "Set Tier Prices")
        case .adjustCosts: return String(localized: "Adjust Costs")
        case .roundCosts: return String(localized: "Round Costs")
        case .spreadCost: return String(localized: "Spread Cost")
        case .multiplyQuantities: return String(localized: "Multiply Quantities")
        case .divideQuantities: return String(localized: "Divide Quantities")
        case .changeCurrency: return String(localized: "Change Currency")
        case .resetDifferenceBase: return String(localized: "Reset Differences")
        }
    }

    private static func count(_ n: Int, one: String.LocalizationValue, many: String.LocalizationValue) -> String {
        n == 1 ? String(localized: one) : String(localized: many)
    }
}

// MARK: - Applying

extension BrickLink.Inventory {
    public typealias Edit = BrickLink.InventoryEdit

    /// Applies `edit`. Throws before changing anything if the edit can't be done.
    @discardableResult
    public mutating func apply(_ edit: Edit) throws -> Edit.Result {
        switch edit {
        case let .set(values, ids):
            return update(ids) { lot, _ in values.forEach { $0.apply(to: &lot) } }
        case let .update(ids, _, change):
            return update(ids, change)
        case let .setNumber(field, value, ids):
            guard field.isEditable, [.integer, .currency, .weight].contains(field.kind) else { return Edit.Result() }
            return update(ids) { lot, base in field.setNumber(value, on: &lot, base: base) }
        case let .setText(field, value, ids):
            guard field.isEditable, field.kind == .text else { return Edit.Result() }
            return update(ids) { lot, _ in field.setText(value, on: &lot) }
        case let .addTags(field, tags, ids):
            guard let keyPath = Self.tagKeyPath(field) else { return Edit.Result() }
            return update(ids) { lot, _ in
                if let merged = BrickLink.Lot.mergeTags(tags, into: lot[keyPath: keyPath]) { lot[keyPath: keyPath] = merged }
            }
        case let .removeTags(field, tag, ids):
            guard let keyPath = Self.tagKeyPath(field) else { return Edit.Result() }
            return update(ids) { lot, _ in lot[keyPath: keyPath] = BrickLink.Lot.removeTag(tag, from: lot[keyPath: keyPath]) }

        case let .changeItem(item, ids):
            return update(ids) { lot, _ in
                lot.color = item.lotColor(preferring: lot.color)
                lot.item = item
            }
        case let .add(lots, modes):
            return add(lots, consolidatingWith: modes)
        case let .insert(lots, after):
            let position = after.flatMap { id in self.lots.firstIndex { $0.id == id }.map { $0 + 1 } } ?? 0
            let new = lots.map(Self.prepareNew)
            self.lots.insert(contentsOf: new, at: position)
            return Edit.Result(changedLots: new.count, insertedLots: new.map(\.id))
        case let .remove(ids):
            let before = lots.count
            lots.removeAll { ids.contains($0.id) }
            return Edit.Result(changedLots: before - lots.count)
        case let .duplicate(ids):
            var result: [BrickLink.Lot] = [], copies: [BrickLink.Lot.ID] = []
            for lot in lots {
                result.append(lot)
                if ids.contains(lot.id) {
                    let copy = lot.duplicated()
                    copies.append(copy.id)
                    result.append(copy)
                }
            }
            lots = result
            return Edit.Result(changedLots: copies.count, insertedLots: copies)

        case let .consolidate(ids, destination, modes, keepEmpty):
            return consolidate(ids, into: destination, modes: modes, keepEmptyLots: keepEmpty)
        case let .copyFields(sources, modes, ids):
            var count = 0
            for i in lots.indices where ids?.contains(lots[i].id) ?? true {
                for source in sources where lots[i].canBeMerged(with: source) {
                    var lot = lots[i]
                    if lot.merge(source, modes: modes) {
                        if lot != lots[i] { lots[i] = lot; count += 1 }
                        break
                    }
                }
            }
            return Edit.Result(changedLots: count)
        case let .subtract(sources):
            return subtract(sources)
        case let .partOut(ids, options):
            return partOut(ids, options: options)

        case let .applySuggestedPrices(ids, prices):
            var skipped = 0
            var result = update(ids) { lot, _ in
                guard let price = prices[lot.id], price.isFinite, price > 0 else { skipped += 1; return }
                if !fuzzyEqual(price, lot.price) { lot.price = price }
            }
            result.skippedLots = skipped
            return result
        case let .adjustPrices(ids, adjustment, tiers):
            guard !adjustment.isZero else { return Edit.Result() }
            return update(ids) { lot, _ in
                let price = max(0, adjustment.applied(to: lot.price))
                guard !fuzzyEqual(price, lot.price) else { return }
                lot.price = price
                if tiers {
                    for i in 0 ..< 3 { lot.tierPrices[i].price = max(0, adjustment.applied(to: lot.tierPrices[i].price)) }
                }
            }
        case let .roundPrices(ids):
            return update(ids) { lot, _ in
                let price = Self.roundedToCents(lot.price)
                if !fuzzyEqual(price, lot.price) { lot.price = price }
            }
        case let .setTierPricesRelative(ids, percentOff):
            let percents = Array((percentOff + [0, 0, 0]).prefix(3)).map(finite)
            guard percents.contains(where: { $0 != 0 }) else { return Edit.Result() }
            return update(ids) { lot, _ in
                guard lot.price != 0 else { return }
                for (i, percent) in percents.enumerated() where percent != 0 {
                    lot.tierPrices[i].price = max(0, lot.price * (100 - percent) / 100)
                }
            }
        case let .adjustCosts(ids, adjustment):
            guard !adjustment.isZero else { return Edit.Result() }
            return update(ids) { lot, _ in
                let cost = max(0, adjustment.applied(to: lot.cost))
                if !fuzzyEqual(cost, lot.cost) { lot.cost = cost }
            }
        case let .roundCosts(ids):
            return update(ids) { lot, _ in
                let cost = Self.roundedToCents(lot.cost)
                if !fuzzyEqual(cost, lot.cost) { lot.cost = cost }
            }
        case let .spreadCost(ids, amount, byWeight):
            let selected = lots.filter { ids.contains($0.id) }
            let total = selected.reduce(0.0) { $0 + (byWeight ? $1.totalWeight : $1.total) }
            guard total != 0, amount.isFinite else { return Edit.Result() }
            let factor = amount / total
            // Unit costs: a lot's share is factor × its total, divided by its quantity.
            return update(ids) { lot, _ in lot.cost = max(0, factor * (byWeight ? lot.weight : lot.price)) }
        case let .multiplyQuantities(ids, factor):
            guard factor != 0, factor != 1 else { return Edit.Result() }
            let limit = Edit.maxQuantity / abs(factor)
            let tooLarge = lots.count { ids.contains($0.id) && abs($0.quantity) > limit }
            guard tooLarge == 0 else { throw BrickLink.InventoryEditError.quantitiesTooLarge(lots: tooLarge, factor: factor) }
            return update(ids) { lot, _ in lot.quantity *= factor }
        case let .divideQuantities(ids, divisor):
            guard divisor > 1 else { return Edit.Result() }
            let indivisible = lots.count { ids.contains($0.id) && abs($0.quantity) % divisor != 0 }
            guard indivisible == 0 else { throw BrickLink.InventoryEditError.quantitiesNotDivisible(lots: indivisible, divisor: divisor) }
            return update(ids) { lot, _ in lot.quantity /= divisor }

        case let .changeCurrency(code, rate):
            guard rate > 0, rate.isFinite, code.count == 3 else { throw BrickLink.InventoryEditError.invalidExchangeRate(code) }
            guard code != currencyCode || rate != 1 || isLegacyCurrency else { return Edit.Result() }
            var result = Edit.Result(changedInventory: true)
            if rate != 1 {
                for i in lots.indices {
                    lots[i].cost *= rate
                    lots[i].price *= rate
                    for t in 0 ..< 3 { lots[i].tierPrices[t].price *= rate }
                }
                result.changedLots = lots.count
            }
            currencyCode = code
            isLegacyCurrency = false
            return result
        case let .resetDifferenceBase(ids):
            var count = 0
            for lot in lots where ids?.contains(lot.id) ?? true {
                if differenceBase[lot.id] != lot { differenceBase[lot.id] = lot; count += 1 }
            }
            return Edit.Result(changedInventory: count > 0)
        }
    }

    /// Groups of mergeable lots among `ids`, in the order given (`consolidateLots`); only groups of
    /// two or more. Show these in a consolidate sheet to pick destinations.
    public func consolidationGroups(_ ids: [BrickLink.Lot.ID]) -> [[BrickLink.Lot.ID]] {
        let byID = Dictionary(lots.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var remaining = ids.compactMap { byID[$0] }
        var groups: [[BrickLink.Lot.ID]] = []
        var i = 0
        while i < remaining.count {
            let lot = remaining[i]
            var group = [lot.id]
            var j = i + 1
            while j < remaining.count {
                if lot.canBeMerged(with: remaining[j]) { group.append(remaining.remove(at: j).id) } else { j += 1 }
            }
            if group.count > 1 { groups.append(group) }
            i += 1
        }
        return groups
    }

    // MARK: Helpers

    /// Applies `change` to each lot in `ids`, counting the lots that really changed.
    private mutating func update(_ ids: Set<BrickLink.Lot.ID>, _ change: (inout BrickLink.Lot, BrickLink.Lot?) -> Void) -> Edit.Result {
        var count = 0
        for i in lots.indices where ids.contains(lots[i].id) {
            var lot = lots[i]
            change(&lot, differenceBase[lot.id])
            if lot != lots[i] {
                lots[i] = lot
                count += 1
            }
        }
        return Edit.Result(changedLots: count)
    }

    private static func tagKeyPath(_ field: BrickLink.LotField) -> WritableKeyPath<BrickLink.Lot, String>? {
        switch field {
        case .remarks: \.remarks
        case .comments: \.comments
        default: nil
        }
    }

    private static func roundedToCents(_ value: Double) -> Double { (value * 100 + 0.5).rounded(.down) / 100 }

    /// A lot about to be added: a fresh identity (callers may add the same lots twice), dated today.
    private static func prepareNew(_ lot: BrickLink.Lot) -> BrickLink.Lot {
        var lot = lot.duplicated()
        if lot.dateAdded == nil { lot.dateAdded = .now }
        return lot
    }

    private mutating func add(_ newLots: [BrickLink.Lot], consolidatingWith modes: BrickLink.FieldMergeModes?) -> Edit.Result {
        var result = Edit.Result()
        for lot in newLots.map(Self.prepareNew) {
            // The last existing (or already added) lot it can be merged with.
            if let modes, let i = lots.lastIndex(where: { $0.canBeMerged(with: lot) }) {
                var merged = lots[i]
                merged.merge(lot, modes: modes)
                merged.quantity += lot.quantity
                merged.have += lot.have
                lots[i] = merged
            } else {
                lots.append(lot)
                result.insertedLots.append(lot.id)
            }
            result.changedLots += 1
        }
        return result
    }

    private mutating func consolidate(_ ids: [BrickLink.Lot.ID], into destination: BrickLink.ConsolidationDestination,
                                      modes: BrickLink.FieldMergeModes, keepEmptyLots: Bool) -> Edit.Result {
        let index = Dictionary(lots.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
        var removed: Set<BrickLink.Lot.ID> = []
        var count = 0
        for group in consolidationGroups(ids) {
            let target: BrickLink.Lot.ID? = switch destination {
            case .first: group.first
            case .last: group.last
            case .lowestIndex: group.min { index[$0]! < index[$1]! }
            case .highestIndex: group.max { index[$0]! < index[$1]! }
            case .highestQuantity: group.reduce(nil) { best, id in best.map { lots[index[id]!].quantity > lots[index[$0]!].quantity ? id : $0 } ?? id }
            case let .chosen(chosen): group.first { chosen.contains($0) }
            }
            guard let target, let targetIndex = index[target] else { continue }
            var consolidated = lots[targetIndex]
            for id in group where id != target {
                let i = index[id]!
                consolidated.merge(lots[i], modes: modes)
                consolidated.quantity += lots[i].quantity
                consolidated.have += lots[i].have
                if keepEmptyLots { lots[i].quantity = 0; lots[i].have = 0 } else { removed.insert(id) }
            }
            lots[targetIndex] = consolidated
            count += group.count
        }
        lots.removeAll { removed.contains($0.id) }
        return Edit.Result(changedLots: count)
    }

    private mutating func subtract(_ sources: [BrickLink.Lot]) -> Edit.Result {
        var changed: Set<BrickLink.Lot.ID> = []
        var added: [BrickLink.Lot] = []
        for source in sources {
            var quantity = source.quantity
            guard source.item != nil, source.color != nil, quantity != 0 else { continue }
            var lastMatch: Int?
            for i in lots.indices where lots[i].canBeMerged(with: source) {
                let available = lots[i].quantity
                if available >= quantity {
                    lots[i].quantity = available - quantity
                    quantity = 0
                } else {
                    lots[i].quantity = 0
                    quantity -= available
                }
                changed.insert(lots[i].id)
                lastMatch = i
                if quantity == 0 { break }
            }
            guard quantity != 0 else { continue }
            if let lastMatch {
                lots[lastMatch].quantity -= quantity
            } else {
                var lot = BrickLink.Lot(item: source.item, color: source.color)
                lot.condition = source.condition
                lot.subCondition = source.subCondition
                lot.quantity = -quantity
                added.append(lot)
            }
        }
        lots += added
        return Edit.Result(changedLots: changed.count + added.count, insertedLots: added.map(\.id))
    }

    private mutating func partOut(_ ids: Set<BrickLink.Lot.ID>, options: BrickLink.PartOutOptions) -> Edit.Result {
        var result: [BrickLink.Lot] = []
        var edit = Edit.Result()
        for lot in lots {
            guard ids.contains(lot.id) else { result.append(lot); continue }
            var lotOptions = options
            lotOptions.quantity = lot.quantity
            lotOptions.condition = lot.condition
            lotOptions.status = lot.status
            let parts = lot.quantity == 0 ? [] : lot.item.map { $0.partOut(color: lot.color, options: lotOptions) } ?? []
            if parts.isEmpty {
                result.append(lot)
                edit.skippedLots += 1
            } else {
                result += parts
                edit.insertedLots += parts.map(\.id)
                edit.changedLots += 1
            }
        }
        lots = result
        return edit
    }
}
