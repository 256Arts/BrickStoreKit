import Foundation

extension BrickLink {
    /// A classified-ad listing (Facebook Marketplace, Kijiji, Craigslist…) made from lots: each set is its own
    /// listing, all minifigures share one. Prices are whole currency units: the lots' BrickLink selling price
    /// (after sale) adjusted by a percentage that never touches the lots.
    public struct MarketplaceListing: Identifiable, Hashable, Sendable {
        public enum Kind: Hashable, Sendable { case set, minifigures }

        /// Buy at least `quantity` minifigures, get `percent` off.
        public struct DiscountTier: Codable, Hashable, Identifiable, Sendable {
            public var id = UUID()
            public var quantity: Int
            public var percent: Int

            public init(quantity: Int, percent: Int) {
                self.quantity = quantity
                self.percent = percent
            }
        }

        public struct Options: Hashable, Sendable {
            /// Percent added to (or, negative, taken off) every BrickLink price.
            public var adjustment: Int
            public var tiers: [DiscountTier]
            public var currencyCode: String
            public var locale: Locale

            public init(adjustment: Int = 0, tiers: [DiscountTier] = DiscountTiers.default.tiers, currencyCode: String = "USD",
                        locale: Locale = .current) {
                self.adjustment = adjustment
                self.tiers = tiers
                self.currencyCode = currencyCode
                self.locale = locale
            }

            /// The tiers that mean something, by quantity (one per quantity).
            public var effectiveTiers: [DiscountTier] {
                var seen = Set<Int>()
                return tiers.filter { $0.quantity > 1 && $0.percent > 0 && $0.percent < 100 }
                    .sorted { $0.quantity < $1.quantity }
                    .filter { seen.insert($0.quantity).inserted }
            }

            /// `price` adjusted and rounded to a whole amount, at least 1.
            public func listingPrice(for price: Double) -> Int {
                let adjusted = price * (1 + Double(adjustment) / 100)
                guard adjusted.isFinite else { return 1 }
                return max(1, Int(adjusted.rounded()))
            }
        }

        /// One lot in a listing.
        public struct Entry: Identifiable, Hashable, Sendable {
            public var id: Lot.ID
            public var lot: Lot
            /// 1-based, as numbered in the images and description.
            public var number: Int
            /// Per unit, whole currency units.
            public var price: Int

            public var name: String { lot.itemName.isEmpty ? lot.itemID : lot.itemName }
            /// The set number buyers search for ("75192", not BrickLink's "75192-1").
            public var displayID: String {
                lot.itemTypeID == "S" && lot.itemID.hasSuffix("-1") ? String(lot.itemID.dropLast(2)) : lot.itemID
            }
        }

        public var id: String
        public var kind: Kind
        public var entries: [Entry]
        public var options: Options

        /// Lots a listing can be made from: included sets and minifigures in stock.
        public static func isListable(_ lot: Lot) -> Bool {
            lot.status != .exclude && lot.quantity > 0 && (lot.itemTypeID == "S" || lot.itemTypeID == "M")
        }

        /// One listing per set lot, then one for all the minifigure lots, in the lots' order.
        public static func listings(for lots: [Lot], options: Options) -> [MarketplaceListing] {
            let lots = lots.filter(isListable)
            func entry(_ lot: Lot, _ number: Int) -> Entry {
                Entry(id: lot.id, lot: lot, number: number, price: options.listingPrice(for: lot.sellingPrice))
            }
            var listings = lots.filter { $0.itemTypeID == "S" }.map { lot in
                MarketplaceListing(id: lot.id.uuidString, kind: .set, entries: [entry(lot, 1)], options: options)
            }
            let minifigures = lots.filter { $0.itemTypeID == "M" }
            if !minifigures.isEmpty {
                listings.append(MarketplaceListing(id: "minifigures", kind: .minifigures,
                                                   entries: minifigures.enumerated().map { entry($1, $0 + 1) }, options: options))
            }
            return listings
        }

        // MARK: Text

        private func money(_ amount: Int) -> String {
            amount.formatted(.currency(code: options.currencyCode).precision(.fractionLength(0)).locale(options.locale))
        }

        public var priceRange: ClosedRange<Int> {
            let prices = entries.map(\.price)
            return (prices.min() ?? 0) ... (prices.max() ?? 0)
        }

        public func priceText(_ amount: Int) -> String { money(amount) }

        /// The tiers as one line: "Buy 5, get 10% off · Buy 15, get 20% off".
        public var tiersText: String {
            options.effectiveTiers.map { String(localized: "Buy \($0.quantity), get \($0.percent)% off") }
                .joined(separator: " · ")
        }

        public var title: String {
            switch kind {
            case .set:
                guard let entry = entries.first else { return "" }
                return String(localized: "LEGO \(entry.displayID) \(entry.name)")
            case .minifigures:
                let range = priceRange
                let prices = range.lowerBound == range.upperBound ? money(range.lowerBound)
                    : "\(money(range.lowerBound))–\(money(range.upperBound))"
                return String(localized: "LEGO Minifigures (\(prices) each)")
            }
        }

        public var description: String {
            switch kind {
            case .set: setDescription
            case .minifigures: minifiguresDescription
            }
        }

        public var price: Int {
            kind == .set ? entries.first?.price ?? 0 : priceRange.lowerBound
        }

        private var setDescription: String {
            guard let entry = entries.first else { return "" }
            let lot = entry.lot
            var lines = [title]
            if let year = lot.item?.yearReleased { lines.append(String(localized: "Released \(String(year))")) }
            lines.append(String(localized: "Condition: \(Self.conditionText(lot))"))
            lines.append(String(localized: "Price: \(money(entry.price))"))
            if lot.quantity > 1 { lines.append(String(localized: "\(lot.quantity) available")) }
            if !lot.comments.isEmpty { lines += ["", lot.comments] }
            return lines.joined(separator: "\n")
        }

        private var minifiguresDescription: String {
            let conditions = Set(entries.map(\.lot.condition))
            let mixed = conditions.count > 1
            var lines = [String(localized: "\(entries.count) LEGO minifigures, priced individually.")]
            if !mixed, let condition = conditions.first {
                lines.append(condition == .new ? String(localized: "All new.")
                    : String(localized: "All used."))
            }
            let tiers = options.effectiveTiers
            if !tiers.isEmpty {
                lines += ["", String(localized: "Bundle deals:")]
                lines += tiers.map { "• " + String(localized: "Buy \($0.quantity), get \($0.percent)% off") }
            }
            lines.append("")
            for entry in entries {
                var line = "\(entry.number). \(entry.name) (\(entry.displayID))"
                if mixed { line += ", " + Self.conditionText(entry.lot) }
                line += " – " + money(entry.price)
                if entry.lot.quantity > 1 { line += " " + String(localized: "(\(entry.lot.quantity) available)") }
                lines.append(line)
            }
            lines += ["", String(localized: "Message me the numbers you'd like.")]
            return lines.joined(separator: "\n")
        }

        public static func conditionText(_ lot: Lot) -> String {
            let condition = lot.condition == .new ? String(localized: "New") : String(localized: "Used")
            let sub: String? = switch lot.subCondition {
            case .none: nil
            case .complete: String(localized: "complete")
            case .incomplete: String(localized: "incomplete")
            case .sealed: String(localized: "sealed")
            }
            return sub.map { "\(condition), \($0)" } ?? condition
        }

        // MARK: Images

        /// Most minifigures in one image.
        public static let maxPerImage = 20

        /// The entries split into images of at most `maxPerImage`, as evenly as possible (sets: one image).
        public var imagePages: [[Entry]] {
            guard entries.count > Self.maxPerImage else { return [entries] }
            let pageCount = (entries.count + Self.maxPerImage - 1) / Self.maxPerImage
            let base = entries.count / pageCount, extra = entries.count % pageCount
            var pages: [[Entry]] = [], start = 0
            for page in 0 ..< pageCount {
                let count = base + (page < extra ? 1 : 0)
                pages.append(Array(entries[start ..< start + count]))
                start += count
            }
            return pages
        }

        /// Columns and rows of a square grid for `count` cells (20 → 5 × 4).
        public static func grid(for count: Int) -> (columns: Int, rows: Int) {
            guard count > 0 else { return (1, 1) }
            let columns = Int(Double(count).squareRoot().rounded(.up))
            return (columns, (count + columns - 1) / columns)
        }
    }

    /// The discount tiers as one JSON `@AppStorage` value (encoded as the plain array, so `rawValue` doesn't recurse).
    public struct DiscountTiers: Hashable, Sendable, RawRepresentable {
        public var tiers: [MarketplaceListing.DiscountTier]

        public init(tiers: [MarketplaceListing.DiscountTier]) { self.tiers = tiers }

        // Not RawRepresentable's rawValue comparison.
        public static func == (a: Self, b: Self) -> Bool { a.tiers == b.tiers }
        public func hash(into hasher: inout Hasher) { hasher.combine(tiers) }

        public static let `default` = DiscountTiers(tiers: [.init(quantity: 5, percent: 10), .init(quantity: 15, percent: 20)])

        public init?(rawValue: String) {
            guard let tiers = try? JSONDecoder().decode([MarketplaceListing.DiscountTier].self, from: Data(rawValue.utf8)) else { return nil }
            self.tiers = tiers
        }

        public var rawValue: String {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            return (try? encoder.encode(tiers)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
        }
    }
}

extension BrickLink.Lot {
    /// Per-unit price after the lot's sale: what a BrickLink buyer pays.
    public var sellingPrice: Double { price * (1 - Double(sale) / 100) }
}
