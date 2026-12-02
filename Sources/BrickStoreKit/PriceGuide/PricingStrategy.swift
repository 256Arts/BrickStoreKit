import Foundation

extension BrickLink {
    /// How the app prices a lot from the market: one price guide value, adjusted, rounded and kept above a
    /// minimum. Add Items pre-fills it, the market check compares lots against it, and Apply Suggested
    /// Prices sets it.
    public struct PricingStrategy: Hashable, Sendable, Codable {
        public enum Rounding: String, CaseIterable, Hashable, Sendable, Codable {
            /// BrickLink's finest precision (0.001).
            case tenthOfCent
            case cent
            case fiveCents
            case tenCents

            public var increment: Double {
                switch self {
                case .tenthOfCent: 0.001
                case .cent: 0.01
                case .fiveCents: 0.05
                case .tenCents: 0.10
                }
            }

            /// Rounds to the nearest increment, but never down to zero.
            public func round(_ value: Double) -> Double {
                guard value > 0, value.isFinite else { return 0 }
                let steps = (value / increment).rounded()
                // Snap to the increment's decimals so 0.15 isn't 0.15000000000000002.
                let decimals = self == .tenthOfCent ? 1000.0 : 100.0
                return (max(1, steps) * increment * decimals).rounded() / decimals
            }
        }

        /// Sold in the last six months, or currently for sale. When the lot's condition has no data for this
        /// period, the other one is used.
        public var time: PriceGuide.Time
        public var price: PriceGuide.PriceType
        /// Percent added to (or, negative, taken off) the price guide value.
        public var adjustment: Double
        public var rounding: Rounding
        /// The lowest price suggested, in the inventory's currency; 0 for none.
        public var minimumPrice: Double

        public init(time: PriceGuide.Time = .pastSix, price: PriceGuide.PriceType = .quantityAverage, adjustment: Double = 0,
                    rounding: Rounding = .cent, minimumPrice: Double = 0) {
            self.time = time
            self.price = price
            self.adjustment = adjustment
            self.rounding = rounding
            self.minimumPrice = minimumPrice
        }

        /// The price guide value (USD) for `condition`: the strategy's period, else the other one; `nil` without data.
        public func guidePrice(in guide: PriceGuide, condition: Condition) -> Double? {
            for time in [time, time == .pastSix ? .current : .pastSix] {
                let value = guide.price(time, condition, price)
                if value > 0, value.isFinite { return value }
            }
            return nil
        }

        /// The suggested price in the inventory's currency (`currencyRate` = USD → it); `nil` without price data.
        public func price(from guide: PriceGuide?, condition: Condition, currencyRate: Double) -> Double? {
            guard let guide, currencyRate > 0, currencyRate.isFinite,
                  let base = guidePrice(in: guide, condition: condition) else { return nil }
            let adjusted = base * currencyRate * (1 + (adjustment.isFinite ? adjustment : 0) / 100)
            guard adjusted > 0 else { return minimumPrice > 0 ? rounding.round(minimumPrice) : nil }
            return max(rounding.round(adjusted), minimumPrice > 0 ? rounding.round(minimumPrice) : 0)
        }

        /// Suggested prices of the lots whose price guide is in `guides`.
        public func suggestedPrices(for lots: some Sequence<Lot>, guides: [PriceGuide.Key: PriceGuide], vatType: VatType = .excluded,
                                    currencyRate: Double) -> [Lot.ID: Double] {
            var result: [Lot.ID: Double] = [:]
            for lot in lots {
                guard let key = lot.priceGuideKey(vatType: vatType),
                      let price = price(from: guides[key], condition: lot.condition, currencyRate: currencyRate) else { continue }
                result[lot.id] = price
            }
            return result
        }
    }

    /// Lots whose price is far from the pricing strategy's suggestion, or that have no price; computed from
    /// cached price guides only.
    public struct MarketCheck: Hashable, Sendable {
        public enum Deviation: Hashable, Sendable {
            case noPrice, belowMarket, aboveMarket
        }

        /// The strategy's price for every checked lot that has price guide data.
        public var suggestedPrices: [Lot.ID: Double] = [:]
        /// Lots priced more than the threshold away from their suggestion, or not at all.
        public var flags: [Lot.ID: Deviation] = [:]
        /// Lots without a cached price guide (not compared, unless they have no price).
        public var uncheckedLots = 0

        public init() {}

        /// Checks lots that are for sale (not excluded) and have an item. `threshold` is in percent of the suggestion.
        public init(lots: some Sequence<Lot>, guides: [PriceGuide.Key: PriceGuide], strategy: PricingStrategy,
                    vatType: VatType = .excluded, currencyRate: Double, threshold: Double) {
            for lot in lots where lot.status != .exclude {
                guard let key = lot.priceGuideKey(vatType: vatType) else { continue }
                let guide = guides[key]
                if guide == nil { uncheckedLots += 1 }
                let suggested = strategy.price(from: guide, condition: lot.condition, currencyRate: currencyRate)
                if let suggested { suggestedPrices[lot.id] = suggested }
                if let deviation = Self.deviation(price: lot.price, suggested: suggested, threshold: threshold) {
                    flags[lot.id] = deviation
                }
            }
        }

        /// How `price` compares with `suggested`: flagged when it's 0, or more than `threshold` percent below or
        /// above. A lot without a suggestion is only flagged when it has no price.
        public static func deviation(price: Double, suggested: Double?, threshold: Double) -> Deviation? {
            guard price > 0 else { return .noPrice }
            guard let suggested, suggested > 0 else { return nil }
            let percent = (price - suggested) / suggested * 100
            // A little slack so a price exactly at the threshold isn't flagged by rounding error.
            let limit = max(0, threshold) + 1e-9
            if percent < -limit { return .belowMarket }
            if percent > limit { return .aboveMarket }
            return nil
        }

        public var flaggedLots: Set<Lot.ID> { Set(flags.keys) }

        public func count(_ deviation: Deviation) -> Int { flags.values.count { $0 == deviation } }
    }
}

extension BrickLink.Lot {
    /// The price guide of this lot's item and color, if it has an item.
    public func priceGuideKey(vatType: BrickLink.VatType = .excluded) -> BrickLink.PriceGuide.Key? {
        item.flatMap { BrickLink.PriceGuide.Key(item: $0, color: color, vatType: vatType) }
    }
}
