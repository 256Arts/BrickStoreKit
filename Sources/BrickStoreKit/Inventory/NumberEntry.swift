import Foundation

extension BrickLink {
    /// What was typed into a number field for one or more lots: a value, or a change relative to each lot's own
    /// value — "+10%", "-0.05", "×2", "/2". A leading sign means relative; "=-5" sets a negative value.
    public enum NumberEntry: Hashable, Sendable {
        case value(Double)
        case add(Double)
        case percent(Double)
        case multiply(Double)
        case divide(Double)

        /// `nil` when `text` isn't a number or a relative change (also for "/0" and "10%" without a sign).
        public init?(_ text: String, locale: Locale = .current) {
            var text = text.trimmingCharacters(in: .whitespaces)
            guard let first = text.first else { return nil }
            let operation: Character? = "+-−–×xX*/÷=".contains(first) ? first : nil
            if operation != nil { text.removeFirst() }
            let isPercent = text.hasSuffix("%")
            if isPercent { text.removeLast() }
            text = text.trimmingCharacters(in: .whitespaces)
            // Only "=" takes a signed number ("=-5"); "+-2" is a typo.
            var sign = 1.0
            if operation == "=", let first = text.first, "-−–".contains(first) {
                sign = -1
                text.removeFirst()
            }
            guard let unsigned = Self.number(text, locale: locale) else { return nil }
            let number = sign * unsigned
            switch operation {
            case "+": self = isPercent ? .percent(number) : .add(number)
            case "-", "−", "–": self = isPercent ? .percent(-number) : .add(-number)
            case _ where isPercent: return nil
            case "×", "x", "X", "*": self = .multiply(number)
            case "/", "÷":
                guard number != 0 else { return nil }
                self = .divide(number)
            default: self = .value(number)
            }
        }

        private static func number(_ text: String, locale: Locale) -> Double? {
            guard !text.isEmpty, text.first != "+", text.first != "-" else { return nil }
            let value = (try? Double(text, format: .number.locale(locale))) ?? Double(text)
            return value.flatMap { $0.isFinite ? $0 : nil }
        }

        /// The new value of a lot whose value is `value`.
        public func applied(to value: Double) -> Double {
            switch self {
            case let .value(new): new
            case let .add(amount): value + amount
            case let .percent(percent): value * (1 + percent / 100)
            case let .multiply(factor): value * factor
            case let .divide(divisor): value / divisor
            }
        }

        public var isRelative: Bool {
            if case .value = self { false } else { true }
        }
    }
}

extension BrickLink.InventoryEdit {
    /// An entry typed into `field` for `lots`: values are set; relative entries change each lot's own value. Uses the
    /// typed edits where one fits (Adjust Prices/Costs, Multiply/Divide Quantities, which refuse impossible results).
    public static func enter(_ entry: BrickLink.NumberEntry, in field: BrickLink.LotField, lots: Set<BrickLink.Lot.ID>) -> Self {
        func integral(_ value: Double) -> Int? { value >= 2 && value == value.rounded() && value <= 1_000_000 ? Int(value) : nil }
        switch (entry, field) {
        case let (.value(value), _): return .setNumber(field, value, lots: lots)
        case let (.add(amount), .price): return .adjustPrices(lots, by: .fixed(amount))
        case let (.percent(percent), .price): return .adjustPrices(lots, by: .percent(percent))
        case let (.add(amount), .cost): return .adjustCosts(lots, by: .fixed(amount))
        case let (.percent(percent), .cost): return .adjustCosts(lots, by: .percent(percent))
        case let (.multiply(factor), .quantity) where integral(factor) != nil: return .multiplyQuantities(lots, by: integral(factor)!)
        case let (.divide(divisor), .quantity) where integral(divisor) != nil: return .divideQuantities(lots, by: integral(divisor)!)
        default:
            let isInteger = field.kind == .integer
            return .update(lots, actionName: String(localized: "Edit \(field.title)")) { lot, base in
                guard field.isEditable, let old = field.number(.init(lot: lot, index: 0, base: base)) else { return }
                var new = entry.applied(to: old)
                guard new.isFinite else { return }
                if isInteger { new = min(max(new.rounded(), -Double(maxQuantity)), Double(maxQuantity)) }
                if new != old { field.setNumber(new, on: &lot, base: base) }
            }
        }
    }
}
