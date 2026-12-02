import Foundation

extension BrickLink {
    /// The questions people ask of an inventory, as one-tap views over its lots (the app's scope bar):
    /// what changed, what needs fixing, what's left out. Each is a predicate on rows; combined with search.
    public enum LotScope: Hashable, Sendable, CaseIterable {
        case all
        /// Changed or added since the difference base (what the next upload sends). Store inventories only.
        case changed
        /// Lots BrickLink would reject or that a refresh couldn't settle (see `Inventory.Row.attention`).
        case needsAttention
        /// `.exclude` lots: kept, but left out of totals and exports.
        case excluded

        public var title: String {
            switch self {
            case .all: String(localized: "All")
            case .changed: String(localized: "Changed")
            case .needsAttention: String(localized: "Needs Attention")
            case .excluded: String(localized: "Excluded")
            }
        }

        /// The scopes that apply to an inventory of `purpose` (the scope bar's segments, before hiding empty ones).
        public static func scopes(for purpose: InventoryPurpose) -> [LotScope] {
            purpose == .store ? allCases : [.all, .needsAttention, .excluded]
        }

        public func contains(_ row: Inventory.Row, purpose: InventoryPurpose) -> Bool {
            switch self {
            case .all: true
            case .changed: purpose == .store && (row.base == nil || row.isChanged)
            case .needsAttention: !row.attention(purpose: purpose).isEmpty
            case .excluded: row.lot.status == .exclude
            }
        }

        /// Lots in each scope.
        public struct Counts: Hashable, Sendable {
            private var counts: [LotScope: Int] = [:]

            public init() {}

            /// Counts `rows` (an inventory's, or those matching a search).
            public init(_ rows: some Sequence<Inventory.Row>, purpose: InventoryPurpose) {
                let scopes = LotScope.scopes(for: purpose)
                for row in rows {
                    for scope in scopes where scope.contains(row, purpose: purpose) { counts[scope, default: 0] += 1 }
                }
            }

            public subscript(scope: LotScope) -> Int { counts[scope] ?? 0 }
        }
    }
}

extension BrickLink.Inventory.Row {
    /// Why a lot needs attention: what BrickLink would reject, or what a store refresh couldn't merge.
    public struct Attention: OptionSet, Hashable, Sendable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }

        /// The item or color isn't in the catalog (unresolved, or no color for a colored item).
        public static let notInCatalog = Attention(rawValue: 1 << 0)
        public static let noQuantity = Attention(rawValue: 1 << 1)
        /// No price on a store lot (other purposes don't need one).
        public static let noPrice = Attention(rawValue: 1 << 2)
        /// Tier prices that don't step down from the price, or tier quantities that don't step up.
        public static let tierPriceConflict = Attention(rawValue: 1 << 3)
        /// Changed both here and on BrickLink (`MergeConflict`).
        public static let mergeConflict = Attention(rawValue: 1 << 4)
    }

    /// What's wrong with the lot; empty when nothing is. Excluded lots never need attention.
    public func attention(purpose: BrickLink.InventoryPurpose) -> Attention {
        guard lot.status != .exclude else { return [] }
        var result: Attention = conflict == nil ? [] : .mergeConflict
        let errors = lot.errorFields
        if lot.isIncomplete || errors.contains(.itemID) || errors.contains(.color) { result.insert(.notInCatalog) }
        if errors.contains(.quantity) { result.insert(.noQuantity) }
        if purpose == .store, errors.contains(.price) { result.insert(.noPrice) }
        if !errors.isDisjoint(with: [.tierP1, .tierP2, .tierP3, .tierQ2, .tierQ3]) { result.insert(.tierPriceConflict) }
        return result
    }
}
