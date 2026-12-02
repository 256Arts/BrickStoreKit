import Foundation

extension BrickLink {
    /// An ordered list of lots plus document metadata — the model behind a `.bsx` file.
    ///
    /// Every lot has a *difference base*: its values when the inventory was loaded (or last
    /// uploaded). Comparing against it yields the lots changed since then, which drives BrickLink
    /// mass-update uploads and is persisted in `.bsx` files as `DifferenceBaseValues`.
    public struct Inventory: Sendable {
        public var lots: [Lot]
        /// ISO 4217 code of all prices in this inventory.
        public var currencyCode: String
        /// The file didn't name a currency (pre-2021 BrickStore files): prices are USD, but the
        /// user may want to convert. Cleared by setting `currencyCode`.
        public var isLegacyCurrency: Bool
        /// The BrickLink order these lots came from, if any (not persisted in `.bsx` files).
        public var orderID: String?
        /// Where the inventory was loaded from or last saved to.
        public var fileURL: URL?
        /// `GuiState` elements read from a `.bsx` file, written back unchanged (BrickStore keeps its
        /// column layout and sort/filter state there).
        public var guiState: [XMLElementNode]
        /// Lot values to diff against, keyed by `Lot.id`. Lots without an entry were added since.
        public var differenceBase: [Lot.ID: Lot]
        /// Lots `sync(withStore:)` couldn't merge cleanly, keyed by `Lot.id` (read through `conflict(for:)`;
        /// entries go stale as lots are edited). Session state, not persisted in `.bsx` files.
        public var conflicts: [Lot.ID: MergeConflict] = [:]
        /// The purpose the file records (`Purpose` attribute in `.bsx`); `nil` for files that don't,
        /// which `purpose` infers from their lots.
        public var recordedPurpose: InventoryPurpose?

        public init(lots: [Lot] = [], currencyCode: String = "USD") {
            self.lots = lots
            self.currencyCode = currencyCode
            self.isLegacyCurrency = false
            self.guiState = []
            self.differenceBase = Dictionary(lots.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        }

        /// The value `lot` is compared against: its stored base, or itself if it was added later.
        public func differenceBase(for lot: Lot) -> Lot {
            differenceBase[lot.id] ?? lot
        }

        /// Whether a lot's store-relevant values differ from its base. Status, reservation and
        /// marker don't count, as in BrickStore's update upload; neither does the have quantity.
        public func isChanged(_ lot: Lot) -> Bool {
            differenceBase[lot.id].map { Self.isChanged(lot, base: $0) } ?? false
        }

        static func isChanged(_ lot: Lot, base: Lot) -> Bool {
            var masked = base
            masked.reserved = lot.reserved
            masked.status = lot.status
            masked.markerText = lot.markerText
            masked.markerColor = lot.markerColor
            masked.have = lot.have
            // Unresolved references count as unchanged while they are the same.
            guard masked.incomplete == lot.incomplete else { return true }
            var current = lot
            masked.incomplete = nil
            current.incomplete = nil
            return !masked.hasSameContent(as: current)
        }

        public var changedLots: [Lot] { lots.filter(isChanged) }

        /// How many lots changed and were added since the base was taken.
        public struct ChangeCounts: Hashable, Sendable {
            public var changed = 0
            public var added = 0
            /// Lots an upload sends.
            public var total: Int { changed + added }

            public init(_ inventory: Inventory) {
                for lot in inventory.lots {
                    if let base = inventory.differenceBase[lot.id] {
                        if Inventory.isChanged(lot, base: base) { changed += 1 }
                    } else {
                        added += 1
                    }
                }
            }
        }
        /// Lots were changed, added or removed since the base was taken: there's something a new
        /// download would replace.
        public var hasChanges: Bool {
            // Removed lots leave their base behind.
            // The have quantity counts here (it isn't uploaded, but replacing the lots would lose it).
            differenceBase.count != lots.count || lots.contains { lot in
                differenceBase[lot.id].map { Self.isChanged(lot, base: $0) || lot.have != $0.have } ?? true
            }
        }
        /// Lots added since the base was taken (they need a mass upload, not an update).
        public var addedLots: [Lot] { lots.filter { differenceBase[$0.id] == nil } }

        /// Makes the current values the new base (after a successful upload, or on demand).
        public mutating func resetDifferenceBase() {
            differenceBase = Dictionary(lots.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        }
    }
}
