import Foundation

extension BrickLink {
    public enum Condition: Hashable, Sendable, CaseIterable {
        case new, used
        /// A wanted list's "any condition" (BrickLink's `X`); other inventories don't use it.
        case any

        /// The conditions a lot can be set to (`any` is only what a wanted list says).
        public static let allCases: [Condition] = [.new, .used]
    }

    public enum SubCondition: Hashable, Sendable, CaseIterable {
        case none, complete, incomplete, sealed
    }

    public enum Stockroom: Hashable, Sendable, CaseIterable {
        case none, a, b, c
    }

    /// Whether a lot counts towards the inventory (`exclude` lots are skipped by every export).
    public enum Status: Hashable, Sendable, CaseIterable {
        case include, exclude, extra
    }

    /// One price break: buyers of at least `quantity` pay `price` per unit.
    public struct TierPrice: Hashable, Sendable {
        public var quantity: Int
        public var price: Double
        public init(quantity: Int = 0, price: Double = 0) {
            self.quantity = quantity
            self.price = price
        }
    }

    /// The raw item/color references of a lot that could not be resolved against the catalog.
    /// Kept as-is so unknown items survive a load/save cycle (`BrickLink::Incomplete`).
    public struct Incomplete: Hashable, Sendable {
        public var itemID = ""
        /// `nil` = unknown (BrickStore's `ItemType::InvalidId`).
        public var itemTypeID: Character?
        public var categoryID = Category.invalidID
        public var colorID = Color.invalidID
        public var itemName = ""
        public var itemTypeName = ""
        public var categoryName = ""
        public var colorName = ""

        public init() {}
    }

    /// A lot: a quantity of one item in one color and condition, with its selling details
    /// (`BrickLink::Lot`).
    public struct Lot: Identifiable, Hashable, Sendable {
        /// Session identity (not persisted); keys the inventory's difference base.
        public internal(set) var id: UUID

        /// Setting both `item` and `color` clears `incomplete`.
        public var item: Item? { didSet { dropIncompleteIfResolved() } }
        public var color: Color? { didSet { dropIncompleteIfResolved() } }
        /// Non-nil while the item or color is unknown to the catalog.
        public var incomplete: Incomplete?

        public var status = Status.include
        public var condition = Condition.new
        public var subCondition = SubCondition.none
        public var quantity = 0
        /// Items already there (Build: have of `quantity` needed; Purchase: received of `quantity`
        /// ordered). BrickStore Swift only (`Have` in `.bsx`, `QTYFILLED` in wanted lists).
        public var have = 0 { didSet { have = max(0, have) } }
        public var bulkQuantity = 1 { didSet { bulkQuantity = max(1, bulkQuantity) } }
        public var price = 0.0
        /// Always three entries (BrickLink's TQ1-3/TP1-3).
        public var tierPrices = Array(repeating: TierPrice(), count: 3) {
            didSet {
                if tierPrices.count != 3 {
                    tierPrices = Array((tierPrices + Array(repeating: TierPrice(), count: 3)).prefix(3))
                }
            }
        }
        /// Sale percentage, -99...100.
        public var sale = 0 { didSet { sale = min(max(sale, -99), 100) } }
        public var cost = 0.0
        public var comments = ""
        public var remarks = ""
        public var retain = false
        public var stockroom = Stockroom.none
        /// BrickLink username the lot is reserved for.
        public var reserved = ""
        /// BrickLink store inventory id (0 = not in a store).
        public var lotID: UInt32 = 0

        public var alternate = false
        public var alternateID = 0
        public var counterPart = false

        public var markerText = ""
        public var markerColor: RGBA?
        public var dateAdded: Date?
        public var dateLastSold: Date?

        /// Per-unit weight in grams overriding the catalog's (0 = use the catalog weight).
        public var customWeight = 0.0 { didSet { if !(customWeight > 0) { customWeight = 0 } } }

        public init(id: UUID = UUID(), item: Item? = nil, color: Color? = nil) {
            self.id = id
            self.item = item
            self.color = color
        }

        mutating func dropIncompleteIfResolved() {
            if item != nil, color != nil, incomplete != nil { incomplete = nil }
        }

        /// A copy with a new identity.
        public func duplicated() -> Lot {
            var copy = self
            copy.id = UUID()
            return copy
        }

        // MARK: Derived values (fall back to the incomplete data, like BrickStore)

        public var category: Category? { item?.category }
        public var itemType: ItemType? { item?.itemType }

        public var itemID: String { item?.id ?? incomplete?.itemID ?? "" }
        public var itemName: String { item?.name ?? incomplete?.itemName ?? "" }
        public var itemTypeID: Character? { item != nil ? itemType?.id : incomplete?.itemTypeID }
        public var itemTypeName: String { item != nil ? itemType?.name ?? "" : incomplete?.itemTypeName ?? "" }
        public var colorID: UInt32 { color?.id ?? incomplete?.colorID ?? 0 }
        public var colorName: String { color?.name ?? incomplete?.colorName ?? "" }
        public var categoryID: UInt32 { item != nil ? category?.id ?? 0 : incomplete?.categoryID ?? 0 }
        public var categoryName: String { item != nil ? category?.name ?? "" : incomplete?.categoryName ?? "" }

        public var isIncomplete: Bool { incomplete != nil }
        public var isMarked: Bool { !markerText.isEmpty || markerColor != nil }
        public var hasCustomWeight: Bool { customWeight > 0 }

        /// Per-unit weight in grams.
        public var weight: Double { hasCustomWeight ? customWeight : item?.weight ?? 0 }

        public var totalWeight: Double {
            get { weight * Double(quantity) }
            set { customWeight = newValue > 0 ? newValue / Double(quantity == 0 ? 1 : abs(quantity)) : 0 }
        }

        public var total: Double { price * Double(quantity) }

        /// BrickStore's `Lot::operator==`: every persisted value, doubles compared fuzzily, ignoring
        /// `id` and the part-out-only alternate/counterpart flags. Incomplete lots never match.
        /// Items and colors compare by BrickLink id: a catalog update replaces the database, and lots
        /// loaded before it must still match lots resolved after.
        public func hasSameContent(as other: Lot) -> Bool {
            incomplete == nil && other.incomplete == nil
                && (item == other.item || (itemTypeID == other.itemTypeID && itemID == other.itemID))
                && colorID == other.colorID
                && status == other.status && condition == other.condition && subCondition == other.subCondition
                && retain == other.retain && stockroom == other.stockroom && lotID == other.lotID
                && reserved == other.reserved && comments == other.comments && remarks == other.remarks
                && quantity == other.quantity && have == other.have && bulkQuantity == other.bulkQuantity
                && tierPrices.map(\.quantity) == other.tierPrices.map(\.quantity)
                && sale == other.sale
                && fuzzyEqual(price, other.price) && fuzzyEqual(cost, other.cost)
                && zip(tierPrices, other.tierPrices).allSatisfy { fuzzyEqual($0.price, $1.price) }
                && fuzzyEqual(customWeight, other.customWeight)
                && markerText == other.markerText && markerColor == other.markerColor
                && dateAdded == other.dateAdded && dateLastSold == other.dateLastSold
        }
    }
}

/// `qFuzzyCompare` for doubles.
func fuzzyEqual(_ a: Double, _ b: Double) -> Bool {
    abs(a - b) * 1_000_000_000_000 <= min(abs(a), abs(b))
}

/// `Utility::fixFinite`: NaN and infinities become 0.
func finite(_ d: Double) -> Double { d.isFinite ? d : 0 }
