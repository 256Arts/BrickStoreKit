import Foundation

extension BrickLink {
    /// How the app prices a lot from the market: one price guide value, adjusted, rounded and kept above a
    /// minimum. Add Items pre-fills it, the market check compares lots against it, and Apply Suggested
    /// Prices sets it.
    public struct PricingStrategy: Hashable, Sendable, Codable {
        /// How a suggestion is rounded, in the inventory currency's minor unit (cents; yen for JPY; fils for KWD).
        /// Patterns that would move a price more than `maximumChange` fall back to `minorUnit`, so cheap parts
        /// stay close to the market. A suggestion is never rounded down to zero.
        public enum Rounding: String, CaseIterable, Hashable, Sendable, Codable {
            /// BrickLink's precision (0.001).
            case exact
            /// The nearest minor unit (0.12, ¥4).
            case minorUnit = "cent"
            /// A round step for the price's magnitude: a tenth of its decade, half its decade from 5 (0.12, 3.50, 27, 65).
            case roundNumber
            /// One minor unit below a round step (0.49, 3.49, 64.99).
            case endingInNine
            /// The nearest number ending in 4 or 9 at the price's scale (0.24, 3.90, 29, 1,240).
            case endingInFourOrNine

            /// The largest relative change a pattern may make before falling back to the nearest minor unit.
            public static let maximumChange = 0.10

            /// Rounds `value` (in `currencyCode`); 0 for a value that isn't positive and finite.
            public func round(_ value: Double, currencyCode: String) -> Double {
                guard value > 0, value.isFinite else { return 0 }
                let digits = Self.fractionDigits(currencyCode)
                let minor = Self.minorUnit(digits)
                let nearest = Self.quantize(value, minor: minor, digits: digits)
                let candidate: Double
                switch self {
                case .exact: return Self.quantize(value, minor: 0.001, digits: 3)
                case .minorUnit: return nearest
                case .roundNumber:
                    let step = Self.step(for: value, minor: minor)
                    candidate = (value / step).rounded() * step
                case .endingInNine:
                    // A step of one minor unit would leave the price unchanged.
                    let step = max(10 * minor, Self.step(for: value, minor: minor))
                    candidate = max(1, ((value + minor) / step).rounded()) * step - minor
                case .endingInFourOrNine:
                    let unit = Self.fourOrNineUnit(for: value, minor: minor, digits: digits)
                    candidate = max(4, (((value / unit) + 1) / 5).rounded() * 5 - 1) * unit
                }
                let rounded = Self.quantize(candidate, minor: minor, digits: digits)
                return abs(rounded - value) <= value * Self.maximumChange + 1e-9 ? rounded : nearest
            }

            /// ISO 4217 minor-unit digits of `currencyCode`, at most BrickLink's 3.
            static func fractionDigits(_ currencyCode: String) -> Int {
                switch currencyCode.uppercased() {
                case "JPY", "KRW", "VND", "CLP", "ISK", "HUF", "TWD", "IDR", "PYG", "UGX", "XAF", "XOF": 0
                case "BHD", "IQD", "JOD", "KWD", "LYD", "OMR", "TND": 3
                default: 2
                }
            }

            private static func minorUnit(_ digits: Int) -> Double { [1, 0.1, 0.01, 0.001][min(max(digits, 0), 3)] }

            /// Snaps to `digits` decimals so 0.15 isn't 0.15000000000000002, never below one `minor`.
            private static func quantize(_ value: Double, minor: Double, digits: Int) -> Double {
                let factor = [1.0, 10, 100, 1000][min(max(digits, 0), 3)]
                return max(minor, (value * factor).rounded() / factor)
            }

            /// The power of ten at or below `value` (corrected for `log10` landing just under an exact power).
            private static func decade(of value: Double) -> Double {
                let scale = pow(10, floor(log10(value)))
                return value >= scale * 10 * (1 - 1e-12) ? scale * 10 : scale
            }

            /// A tenth of the price's decade, or half of it from a leading 5 (where a tenth is under 2% of the price);
            /// never finer than a minor unit.
            private static func step(for value: Double, minor: Double) -> Double {
                let scale = decade(of: value)
                let mantissa = value / scale
                let multiplier = mantissa >= 5 ? 0.5 : 0.1
                return max(minor, scale * multiplier)
            }

            /// The digit that ends in 4 or 9: the minor unit below 1, tenths below 10 (whole units for currencies
            /// without decimals), then units, then a hundredth of the decade (tens from 1,000).
            private static func fourOrNineUnit(for value: Double, minor: Double, digits: Int) -> Double {
                if digits > 0, value < 1 { return minor }
                if digits > 0, value < 10 { return max(minor, 0.1) }
                return value < 100 ? 1 : max(1, decade(of: value) / 100)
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
        /// Leaves lots that have a comment out of suggested prices and the market check.
        public var excludesCommentedLots: Bool

        public init(time: PriceGuide.Time = .pastSix, price: PriceGuide.PriceType = .quantityAverage, adjustment: Double = 0,
                    rounding: Rounding = .minorUnit, minimumPrice: Double = 0,
                    excludesCommentedLots: Bool = false) {
            self.time = time
            self.price = price
            self.adjustment = adjustment
            self.rounding = rounding
            self.minimumPrice = minimumPrice
            self.excludesCommentedLots = excludesCommentedLots
        }

        /// The price guide value (USD) for `condition`: the strategy's period, else the other one; `nil` without data.
        public func guidePrice(in guide: PriceGuide, condition: Condition) -> Double? {
            for time in [time, time == .pastSix ? .current : .pastSix] {
                let value = guide.price(time, condition, price)
                if value > 0, value.isFinite { return value }
            }
            return nil
        }

        /// The suggested price in the inventory's currency (`currencyRate` = USD → it, rounded for `currencyCode`);
        /// `nil` without price data.
        public func price(from guide: PriceGuide?, condition: Condition, currencyRate: Double, currencyCode: String) -> Double? {
            guard let guide, currencyRate > 0, currencyRate.isFinite,
                  let base = guidePrice(in: guide, condition: condition) else { return nil }
            let adjusted = base * currencyRate * (1 + (adjustment.isFinite ? adjustment : 0) / 100)
            // The minimum is what was typed, at BrickLink's precision; it isn't rounded to the pattern.
            let minimum = minimumPrice > 0 && minimumPrice.isFinite ? Rounding.exact.round(minimumPrice, currencyCode: currencyCode) : 0
            guard adjusted > 0 else { return minimum > 0 ? minimum : nil }
            return max(rounding.round(adjusted, currencyCode: currencyCode), minimum)
        }

        /// Suggested prices of the lots whose price guide is in `guides`.
        public func suggestedPrices(for lots: some Sequence<Lot>, guides: [PriceGuide.Key: PriceGuide], vatType: VatType = .excluded,
                                    currencyRate: Double, currencyCode: String) -> [Lot.ID: Double] {
            var result: [Lot.ID: Double] = [:]
            for lot in lots where !(excludesCommentedLots && !lot.comments.isEmpty) {
                guard let key = lot.priceGuideKey(vatType: vatType),
                      let price = price(from: guides[key], condition: lot.condition, currencyRate: currencyRate,
                                          currencyCode: currencyCode) else { continue }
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
                    vatType: VatType = .excluded, currencyRate: Double, currencyCode: String, threshold: Double) {
            for lot in lots where lot.status != .exclude && !(strategy.excludesCommentedLots && !lot.comments.isEmpty) {
                guard let key = lot.priceGuideKey(vatType: vatType) else { continue }
                let guide = guides[key]
                if guide == nil { uncheckedLots += 1 }
                let suggested = strategy.price(from: guide, condition: lot.condition, currencyRate: currencyRate,
                                               currencyCode: currencyCode)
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
