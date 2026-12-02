import Foundation

extension BrickLink {
    /// A lot's unit price before and after an edit.
    public struct PriceChange: Identifiable, Hashable, Sendable {
        public let id: Lot.ID
        public let oldPrice: Double
        public let newPrice: Double

        public init(id: Lot.ID, oldPrice: Double, newPrice: Double) {
            self.id = id
            self.oldPrice = oldPrice
            self.newPrice = newPrice
        }

        public var absDelta: Double { abs(newPrice - oldPrice) }

        public var pctDelta: Double {
            guard oldPrice > 0 else { return 0 }
            return absDelta / oldPrice
        }

        /// How notable the change is: the relative change weighted by the log of the absolute one, which compresses
        /// price ranges across orders of magnitude, so neither a 1¢ part doubling nor a set moving 2% dominates.
        public var logScaledScore: Double {
            guard oldPrice > 0, absDelta > 0 else { return 0 }
            return log1p(absDelta) * pctDelta
        }
    }
}

extension BrickLink.InventoryEdit.Preview {
    /// The most notable of `priceChanges`, most notable first.
    public func notablePriceChanges(limit: Int) -> [BrickLink.PriceChange] {
        Array(priceChanges.lazy.filter { $0.logScaledScore > 0 }.sorted { $0.logScaledScore > $1.logScaledScore }.prefix(limit))
    }
}
