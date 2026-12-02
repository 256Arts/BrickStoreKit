import Foundation

extension BrickLink {
    /// What an inventory is for. It only changes defaults — which columns, inspector fields, actions and
    /// totals the app shows first — never what an inventory can hold or do.
    public enum InventoryPurpose: String, CaseIterable, Codable, Hashable, Sendable {
        /// The BrickLink store, or lots being prepared for uploading to it.
        case store = "Store"
        /// What the user owns.
        case collection = "Collection"
        /// Parts needed for a set or MOC: `Lot.quantity` is what's needed, `Lot.have` what's there.
        case build = "Build"
        /// An order or cart being checked as it arrives: `Lot.have` is what was received.
        case purchase = "Purchase"

        public var title: String {
            switch self {
            case .store: String(localized: "Store")
            case .collection: String(localized: "Collection")
            case .build: String(localized: "Build")
            case .purchase: String(localized: "Purchase")
            }
        }

        /// Whether lots track a have quantity against `quantity` (have/need, received/ordered).
        public var tracksHave: Bool { self == .build || self == .purchase }
    }
}

extension BrickLink.Inventory {
    /// What the inventory is for: the recorded purpose, or one inferred from its lots for files that
    /// don't record one (desktop BrickStore's). Setting it records it.
    public var purpose: BrickLink.InventoryPurpose {
        get { recordedPurpose ?? inferredPurpose }
        set { recordedPurpose = newValue }
    }

    /// Lots with BrickLink lot ids came from a store; anything else is taken for a collection.
    public var inferredPurpose: BrickLink.InventoryPurpose {
        lots.contains { $0.lotID != 0 } ? .store : .collection
    }

    /// Have/need progress (Build and Purchase inventories).
    public var haveProgress: BrickLink.HaveProgress { BrickLink.HaveProgress(lots: lots) }
}

extension BrickLink {
    /// How far along a build (or a received order) is: items had against items needed, per lot capped
    /// at what's needed so extras don't make up for missing parts. Excluded lots don't count.
    public struct HaveProgress: Hashable, Sendable {
        public var have = 0
        public var need = 0
        /// Lots that have everything they need.
        public var completeLots = 0
        public var lots = 0

        public init(lots: some Sequence<Lot>) {
            for lot in lots where lot.status != .exclude {
                let need = max(lot.quantity, 0)
                self.need += need
                have += min(max(lot.have, 0), need)
                self.lots += 1
                if lot.have >= need { completeLots += 1 }
            }
        }

        /// 0...1; 1 for nothing needed.
        public var fraction: Double { need == 0 ? 1 : Double(have) / Double(need) }
        public var isComplete: Bool { have >= need }
    }
}

extension BrickLink.Lot {
    /// Still needs items: has fewer than its quantity.
    public var isMissingItems: Bool { have < quantity }
}
