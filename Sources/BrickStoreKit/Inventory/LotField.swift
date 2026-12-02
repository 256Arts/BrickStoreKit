import Foundation

extension BrickLink {
    /// A column of the lot table (`DocumentModel::Field`): its title, how it filters and sorts, and
    /// how it's edited. Raw values match BrickStore's column indexes.
    public enum LotField: Int, CaseIterable, Hashable, Sendable, Identifiable {
        case index, status, picture, itemID, description, condition, color
        case quantityOrig, quantityDiff, quantity, priceOrig, priceDiff, price, total, cost
        case bulk, sale, comments, remarks, category, itemType
        case tierQ1, tierP1, tierQ2, tierP2, tierQ3, tierP3
        case lotID, retain, stockroom, reserved, totalWeight, yearReleased, marker
        case dateAdded, dateLastSold, weight, alternateIDs
        /// BrickStore Swift only (Build and Purchase inventories).
        case have

        public enum Kind: Hashable, Sendable {
            case text, integer, currency, weight, date, enumeration, picture
        }

        public var id: Self { self }

        /// Stable key for persisted column layouts.
        public var key: String { String(describing: self) }

        public var title: String {
            switch self {
            case .index: String(localized: "Index")
            case .status: String(localized: "Status")
            case .picture: String(localized: "Image")
            case .itemID: String(localized: "Item ID")
            case .description: String(localized: "Description")
            case .condition: String(localized: "Condition")
            case .color: String(localized: "Color")
            case .quantityOrig: String(localized: "Orig. Quantity")
            case .quantityDiff: String(localized: "Diff. Quantity")
            case .quantity: String(localized: "Quantity")
            case .priceOrig: String(localized: "Orig. Price")
            case .priceDiff: String(localized: "Diff. Price")
            case .price: String(localized: "Price")
            case .total: String(localized: "Total")
            case .cost: String(localized: "Cost")
            case .bulk: String(localized: "Bulk")
            case .sale: String(localized: "Sale")
            case .comments: String(localized: "Comments")
            case .remarks: String(localized: "Remarks")
            case .category: String(localized: "Category")
            case .itemType: String(localized: "Item Type")
            case .tierQ1: String(localized: "Tier Q1")
            case .tierP1: String(localized: "Tier P1")
            case .tierQ2: String(localized: "Tier Q2")
            case .tierP2: String(localized: "Tier P2")
            case .tierQ3: String(localized: "Tier Q3")
            case .tierP3: String(localized: "Tier P3")
            case .lotID: String(localized: "Lot ID")
            case .retain: String(localized: "Retain")
            case .stockroom: String(localized: "Stockroom")
            case .reserved: String(localized: "Reserved")
            case .totalWeight: String(localized: "Total Weight")
            case .yearReleased: String(localized: "Year")
            case .marker: String(localized: "Marker")
            case .dateAdded: String(localized: "Added")
            case .dateLastSold: String(localized: "Last Sold")
            case .weight: String(localized: "Weight")
            case .alternateIDs: String(localized: "Alternate ID")
            case .have: String(localized: "Have")
            }
        }

        public var kind: Kind {
            switch self {
            case .picture: .picture
            case .status, .condition, .retain, .stockroom: .enumeration
            case .index, .quantityOrig, .quantityDiff, .quantity, .bulk, .sale, .tierQ1, .tierQ2, .tierQ3, .lotID,
                 .yearReleased, .have: .integer
            case .priceOrig, .priceDiff, .price, .total, .cost, .tierP1, .tierP2, .tierP3: .currency
            case .weight, .totalWeight: .weight
            case .dateAdded, .dateLastSold: .date
            case .itemID, .description, .color, .comments, .remarks, .category, .itemType, .reserved, .marker,
                 .alternateIDs: .text
            }
        }

        /// Editable in place. Item and color are changed through the catalog picker instead.
        public var isEditable: Bool {
            switch self {
            case .index, .picture, .itemID, .description, .color, .quantityOrig, .priceOrig, .total, .category,
                 .itemType, .lotID, .yearReleased, .dateAdded, .dateLastSold, .alternateIDs: false
            default: true
            }
        }

        public var isFilterable: Bool { self != .picture }

        /// The words an enumeration field matches in filters, by value (`Column::enumValues`).
        public var enumValues: [(value: Int, name: String)] {
            switch self {
            case .status:
                [(Status.include.filterValue, String(localized: "Include")),
                 (Status.extra.filterValue, String(localized: "Extra")),
                 (Status.exclude.filterValue, String(localized: "Exclude"))]
            case .condition:
                [(0, String(localized: "New")), (1, String(localized: "Used"))]
            case .retain:
                [(1, String(localized: "Yes")), (0, String(localized: "No"))]
            case .stockroom:
                [(0, String(localized: "None")), (1, "A"), (2, "B"), (3, "C")]
            default: []
            }
        }

        // MARK: Values

        /// The value of an enumeration field.
        func enumValue(_ row: Inventory.Row) -> Int? {
            let lot = row.lot
            switch self {
            case .status: return lot.status.filterValue
            case .condition: return lot.condition == .new ? 0 : 1
            case .retain: return lot.retain ? 1 : 0
            case .stockroom: return BrickLink.Stockroom.allCases.firstIndex(of: lot.stockroom)
            default: return nil
            }
        }

        /// The value of a numeric field (integers, prices, weights in grams); `nil` for others.
        public func number(_ row: Inventory.Row) -> Double? {
            let lot = row.lot, base = row.base
            switch self {
            case .index: return Double(row.index + 1)
            case .quantityOrig: return Double(base?.quantity ?? 0)
            case .quantityDiff: return Double(base.map { lot.quantity - $0.quantity } ?? 0)
            case .quantity: return Double(lot.quantity)
            case .have: return Double(lot.have)
            case .priceOrig: return base?.price ?? 0
            case .priceDiff: return base.map { lot.price - $0.price } ?? 0
            case .price: return lot.price
            case .total: return lot.total
            case .cost: return lot.cost
            case .bulk: return Double(lot.bulkQuantity)
            case .sale: return Double(lot.sale)
            case .tierQ1, .tierQ2, .tierQ3: return Double(lot.tierPrices[tier].quantity)
            case .tierP1, .tierP2, .tierP3: return lot.tierPrices[tier].price
            case .lotID: return Double(lot.lotID)
            case .yearReleased: return Double(lot.item?.yearReleased ?? 0)
            case .weight: return lot.weight
            case .totalWeight: return lot.totalWeight
            default: return nil
            }
        }

        public func date(_ row: Inventory.Row) -> Date? {
            switch self {
            case .dateAdded: row.lot.dateAdded
            case .dateLastSold: row.lot.dateLastSold
            default: nil
            }
        }

        /// The text of a text field.
        public func text(_ row: Inventory.Row) -> String? {
            let lot = row.lot
            switch self {
            case .itemID: return lot.itemID
            case .description: return lot.itemName
            case .color: return lot.colorName
            case .comments: return lot.comments
            case .remarks: return lot.remarks
            case .category: return lot.categoryName
            case .itemType: return lot.itemTypeName
            case .reserved: return lot.reserved
            case .marker: return lot.markerText
            case .alternateIDs: return lot.item?.alternateIDs ?? ""
            default: return nil
            }
        }

        /// What text filters ("contains", "starts with"…) match against, like the table's display text.
        public func displayText(_ row: Inventory.Row) -> String {
            switch kind {
            case .text: return text(row) ?? ""
            case .enumeration:
                let value = enumValue(row)
                return enumValues.first { $0.value == value }?.name ?? ""
            case .picture: return ""
            case .date: return date(row)?.formatted(date: .abbreviated, time: .omitted) ?? ""
            case .integer:
                if self == .yearReleased {
                    guard let from = row.lot.item?.yearReleased else { return "-" }
                    let to = row.lot.item?.yearLastProduced ?? from
                    return to == from ? String(from) : "\(from) - \(to)"
                }
                if self == .lotID { return row.lot.lotID == 0 ? "" : String(row.lot.lotID) }
                return Int(number(row) ?? 0).formatted()
            case .currency:
                return (number(row) ?? 0).formatted(.number.precision(.fractionLength(2...3)))
            case .weight:
                return Measurement(value: number(row) ?? 0, unit: UnitMass.grams)
                    .formatted(.measurement(width: .abbreviated, usage: .asProvided, numberFormatStyle: .number.precision(.fractionLength(0...2))))
            }
        }

        /// Orders two rows by this field (`Column::compareFn`, defaulting to the field's value).
        public func compare(_ a: Inventory.Row, _ b: Inventory.Row) -> ComparisonResult {
            switch self {
            case .status:
                let l = a.lot, r = b.lot
                return firstDifference(compareValues(l.status.sortValue, r.status.sortValue),
                                       compareValues(l.counterPart ? 1 : 0, r.counterPart ? 1 : 0),
                                       compareValues(l.alternateID, r.alternateID),
                                       compareValues(l.alternate ? 1 : 0, r.alternate ? 1 : 0))
            case .condition:
                return firstDifference(compareValues(a.lot.condition == .new ? 0 : 1, b.lot.condition == .new ? 0 : 1),
                                       compareValues(a.lot.subCondition.sortValue, b.lot.subCondition.sortValue))
            case .picture:
                return a.lot.itemID.localizedStandardCompare(b.lot.itemID)
            case .marker:
                let order = a.lot.markerText.localizedStandardCompare(b.lot.markerText)
                guard order == .orderedSame else { return order }
                return compareValues(a.lot.markerColor.map(\.packed) ?? 0, b.lot.markerColor.map(\.packed) ?? 0)
            case .color:
                return a.lot.colorName.localizedCompare(b.lot.colorName)
            default:
                switch kind {
                case .text: return (text(a) ?? "").localizedStandardCompare(text(b) ?? "")
                case .enumeration: return compareValues(enumValue(a) ?? 0, enumValue(b) ?? 0)
                case .date: return compareValues(date(a) ?? .distantPast, date(b) ?? .distantPast)
                case .integer, .currency, .weight: return compareValues(number(a) ?? 0, number(b) ?? 0)
                case .picture: return .orderedSame
                }
            }
        }

        // MARK: Editing

        /// Sets a numeric field; Diff fields set the value relative to the difference base.
        public func setNumber(_ value: Double, on lot: inout Lot, base: Lot?) {
            let value = finite(value)
            switch self {
            case .quantity: lot.quantity = Int(value.rounded())
            case .have: lot.have = Int(value.rounded())
            case .quantityDiff: if let base { lot.quantity = base.quantity + Int(value.rounded()) }
            case .price: lot.price = max(0, value)
            case .priceDiff: if let base { lot.price = max(0, base.price + value) }
            case .cost: lot.cost = max(0, value)
            case .bulk: lot.bulkQuantity = Int(value.rounded())
            case .sale: lot.sale = Int(value.rounded())
            case .tierQ1, .tierQ2, .tierQ3: lot.tierPrices[tier].quantity = max(0, Int(value.rounded()))
            case .tierP1, .tierP2, .tierP3: lot.tierPrices[tier].price = max(0, value)
            case .weight: lot.customWeight = value
            case .totalWeight: lot.totalWeight = value
            default: assertionFailure("\(self) isn't an editable number")
            }
        }

        /// Sets a free-text field.
        public func setText(_ value: String, on lot: inout Lot) {
            switch self {
            case .comments: lot.comments = value
            case .remarks: lot.remarks = value
            case .reserved: lot.reserved = value
            case .marker: lot.markerText = value
            default: assertionFailure("\(self) isn't editable text")
            }
        }

        private var tier: Int {
            switch self {
            case .tierQ1, .tierP1: 0
            case .tierQ2, .tierP2: 1
            default: 2
            }
        }
    }
}

extension BrickLink.Status {
    /// `BrickLink::Status` raw values (Include, Exclude, Extra).
    var sortValue: Int {
        switch self {
        case .include: 0
        case .exclude: 1
        case .extra: 2
        }
    }

    var filterValue: Int { sortValue }
}

extension BrickLink.SubCondition {
    var sortValue: Int { BrickLink.SubCondition.allCases.firstIndex(of: self) ?? 0 }
}

extension BrickLink.RGBA {
    var packed: UInt32 { UInt32(red) << 24 | UInt32(green) << 16 | UInt32(blue) << 8 | UInt32(alpha) }
}

func compareValues<T: Comparable>(_ a: T, _ b: T) -> ComparisonResult {
    a < b ? .orderedAscending : a > b ? .orderedDescending : .orderedSame
}

func firstDifference(_ orders: ComparisonResult...) -> ComparisonResult {
    orders.first { $0 != .orderedSame } ?? .orderedSame
}
