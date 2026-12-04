import Foundation

extension BrickLink {
    /// One term of a lot filter: `[FIELD] [COMPARISON] TEXT`, combined with the next term by
    /// `combination` (BrickStore's `Filter`). Parse user input with `Filter.parse(_:)`.
    public struct Filter: Hashable, Sendable {
        public enum Comparison: Hashable, Sendable, CaseIterable {
            case matches, doesNotMatch, `is`, isNot, less, lessEqual, greater, greaterEqual
            case startsWith, doesNotStartWith, endsWith, doesNotEndWith

            /// Whether this compares values (numbers, dates, enum values) rather than display text.
            var comparesValues: Bool {
                switch self {
                case .is, .isNot, .less, .lessEqual, .greater, .greaterEqual: true
                default: false
                }
            }
        }

        public enum Combination: Hashable, Sendable {
            case and, or
        }

        /// `nil` matches the text fields (`textFields`: name, ID, color, remarks, comments), or every
        /// field when `matchesAnyField` (typed `any:`). "Contains" matches the start of words (`containsWordPrefix`).
        public var field: LotField?
        /// An explicit "Any" field: `nil` `field` searches every column, not just the text fields.
        public var matchesAnyField: Bool
        public var comparison: Comparison
        public var expression: String
        /// How this term combines with the next one.
        public var combination: Combination

        public init(field: LotField? = nil, matchesAnyField: Bool = false, comparison: Comparison = .matches,
                    expression: String, combination: Combination = .and) {
            self.field = field
            self.matchesAnyField = field == nil && matchesAnyField
            self.comparison = comparison
            self.expression = expression
            self.combination = combination
        }

        /// What plain search text (no field) looks at: what people search an inventory by.
        public static let textFields: [LotField] = [.description, .itemID, .alternateIDs, .color, .remarks, .comments]

        /// Whether `row` passes all `filters`, evaluated left to right like BrickStore (no precedence).
        public static func matches(_ filters: [Filter], _ row: Inventory.Row) -> Bool {
            filters.isEmpty || Matcher(filters).matches(row)
        }

        /// "Color contains blue", for tokens and tooltips.
        public var label: String {
            var parts: [String] = []
            if field != nil || comparison != .matches || matchesAnyField {
                parts.append(field?.title ?? Syntax.anyFieldName)
                parts.append(Syntax.label(for: comparison))
            }
            parts.append(Syntax.quoted(expression))
            return parts.joined(separator: " ")
        }
    }
}

// MARK: - Matching

extension BrickLink.Filter {
    /// Filters with their expressions parsed once, for matching many rows.
    public struct Matcher {
        private let terms: [Term]

        public init(_ filters: [BrickLink.Filter]) {
            terms = filters.map(Term.init)
        }

        /// `DocumentModel::filterAcceptsLot`.
        public func matches(_ row: BrickLink.Inventory.Row) -> Bool {
            guard !terms.isEmpty else { return true }
            var result = false
            var next = Combination.or
            for term in terms {
                // Short circuit.
                if (next == .and && !result) || (next == .or && result) {
                    next = term.filter.combination
                    continue
                }
                let fields = term.filter.field.map { [$0] }
                    ?? (term.filter.matchesAnyField ? BrickLink.LotField.allCases : BrickLink.Filter.textFields)
                let termResult = fields.contains { $0.isFilterable && term.matches(row, field: $0) }
                result = next == .and ? result && termResult : result || termResult
                next = term.filter.combination
            }
            return result
        }
    }

    struct Term {
        let filter: BrickLink.Filter
        let integer: Int?
        let double: Double?
        let date: Date?
        let wildcard: NSRegularExpression?

        init(_ filter: BrickLink.Filter) {
            self.filter = filter
            let expression = filter.expression
            let formatter = NumberFormatter()
            formatter.numberStyle = .decimal
            let number = formatter.number(from: expression)
            double = number?.doubleValue ?? Double(expression)
            integer = double.flatMap { $0.rounded() == $0 && !expression.contains(formatter.decimalSeparator) ? Int(exactly: $0) : nil }
            date = Self.parseDate(expression)
            wildcard = expression.contains(where: { "?*[".contains($0) }) ? Self.wildcardRegex(expression) : nil
        }

        func matches(_ row: BrickLink.Inventory.Row, field: BrickLink.LotField) -> Bool {
            let s1 = filter.expression
            if !filter.comparison.comparesValues {
                let s2 = field.displayText(row)
                guard !s1.isEmpty else { return true }
                switch filter.comparison {
                case .startsWith: return s2.lowercased().hasPrefix(s1.lowercased())
                case .doesNotStartWith: return !s2.lowercased().hasPrefix(s1.lowercased())
                case .endsWith: return s2.lowercased().hasSuffix(s1.lowercased())
                case .doesNotEndWith: return !s2.lowercased().hasSuffix(s1.lowercased())
                default:
                    let found = if let wildcard {
                        wildcard.firstMatch(in: s2, range: NSRange(s2.startIndex..., in: s2)) != nil
                    } else {
                        s2.containsWordPrefix(s1)
                    }
                    return filter.comparison == .matches ? found : !found
                }
            }

            // Value comparisons: (filter value, lot value) as comparable integers, else text.
            let values: (Int64, Int64)? = switch field.kind {
            case .enumeration:
                (Int64(field.enumValues.first { $0.name.caseInsensitiveCompare(s1) == .orderedSame }?.value ?? -1),
                 Int64(field.enumValue(row) ?? 0))
            case .integer:
                integer.map { (Int64($0), Int64(field.number(row) ?? 0)) }
            case .currency, .weight:
                double.map { (Int64(($0 * 1000).rounded()), Int64(((field.number(row) ?? 0) * 1000).rounded())) }
            case .date:
                date.flatMap { date in
                    field.date(row).map { (Self.day(date), Self.day($0)) }
                }
            case .text, .picture:
                nil
            }
            guard let (i1, i2) = values else {
                // Remarks hold storage locations: "is" means one of them (a whole word), not the whole text.
                if field == .remarks, filter.comparison == .is || filter.comparison == .isNot {
                    let found = !s1.isEmpty && field.displayText(row).containsWord(s1)
                    return filter.comparison == .is ? found : !found
                }
                let equal = field.displayText(row).caseInsensitiveCompare(s1) == .orderedSame
                switch filter.comparison {
                case .is: return equal
                case .isNot: return !equal
                default: return false
                }
            }
            switch filter.comparison {
            case .is: return i2 == i1
            case .isNot: return i2 != i1
            case .less: return i2 < i1
            case .lessEqual: return i2 <= i1
            case .greater: return i2 > i1
            case .greaterEqual: return i2 >= i1
            default: return false
            }
        }

        private static func day(_ date: Date) -> Int64 {
            Int64(Calendar.current.ordinality(of: .day, in: .era, for: date) ?? 0)
        }

        private static func parseDate(_ string: String) -> Date? {
            guard string.contains(where: \.isNumber) else { return nil }
            let formatter = DateFormatter()
            formatter.timeStyle = .none
            for style in [DateFormatter.Style.long, .medium, .short] {
                formatter.dateStyle = style
                if let date = formatter.date(from: string) { return date }
            }
            formatter.dateFormat = "yyyy-MM-dd"
            return formatter.date(from: string)
        }

        /// `QRegularExpression::wildcardToRegularExpression`: `*`, `?` and `[…]` (with `[!…]`),
        /// matching the whole text, case-insensitively.
        private static func wildcardRegex(_ wildcard: String) -> NSRegularExpression? {
            var pattern = ""
            var chars = wildcard.makeIterator()
            while let c = chars.next() {
                switch c {
                case "*": pattern += ".*"
                case "?": pattern += "."
                case "[":
                    pattern += "["
                    var first = true
                    while let d = chars.next() {
                        if first, d == "!" { pattern += "^" } else if d == "]" { pattern += "]"; break } else if d == "\\" {
                            pattern += "\\\\"
                        } else {
                            pattern.append(d)
                        }
                        first = false
                    }
                default: pattern += NSRegularExpression.escapedPattern(for: String(c))
                }
            }
            return try? NSRegularExpression(pattern: "\\A(?:\(pattern))\\z", options: [.caseInsensitive])
        }
    }
}

// MARK: - Parsing

extension BrickLink.Filter {
    /// Parses filter text (`Filter::Parser::parse`): terms like `brick`, `color is blue`,
    /// `quantity >= 10` or the shorthand `color:blue` / `qty>5`, joined by `and`/`or`/`&&`/`||`.
    /// Field names are the column titles (spaces optional); comparisons default to "contains".
    ///
    /// More lenient than BrickStore: multi-word field names and comparisons ("is not") work
    /// unquoted, and terms without a combination are joined with "and".
    public static func parse(_ string: String) -> [BrickLink.Filter] {
        let words = Syntax.words(in: string)
        var filters: [BrickLink.Filter] = []
        var filter = BrickLink.Filter(expression: "")
        var hasTerm = false
        var quoted = false
        var i = 0

        func finish(_ combination: Combination) {
            filter.combination = combination
            // A field or comparison without text yet (still typing) doesn't filter.
            if !filter.expression.isEmpty || quoted { filters.append(filter) }
            filter = BrickLink.Filter(expression: "")
            hasTerm = false
            quoted = false
        }

        func isCombination(_ i: Int) -> Bool {
            i < words.count && !words[i].isQuoted && Syntax.combination(words[i].text) != nil
        }

        while i < words.count {
            if hasTerm {
                // A combination, or an implicit "and" before the next term.
                if isCombination(i) {
                    finish(Syntax.combination(words[i].text)!)
                    i += 1
                } else {
                    finish(.and)
                }
                continue
            }
            hasTerm = true
            if let shorthand = Syntax.splitShorthand(words[i]) {
                // FIELD:TEXT, FIELD>TEXT, or FIELD: TEXT
                filter.field = shorthand.field
                filter.matchesAnyField = shorthand.field == nil
                filter.comparison = shorthand.comparison
                i += 1
                if let value = shorthand.value {
                    filter.expression = value
                    continue
                }
            } else if let (field, length) = Syntax.field(at: i, in: words) {
                // FIELD [COMPARISON] TEXT
                filter.field = field
                filter.matchesAnyField = field == nil
                i += length
                if i < words.count, let (comparison, length) = Syntax.comparison(at: i, in: words) {
                    filter.comparison = comparison
                    i += length
                } else if i < words.count, !words[i].isQuoted,
                          let (comparison, rest) = Syntax.symbolPrefix(of: words[i].text), !rest.isEmpty {
                    filter.comparison = comparison
                    filter.expression = rest
                    i += 1
                    continue
                }
            }
            // TEXT (a combination right after a field means the text is still missing)
            if i < words.count, !(filter.field != nil && isCombination(i)) {
                filter.expression = words[i].text
                quoted = words[i].isQuoted
                i += 1
            }
        }
        finish(.and)
        return filters
    }

    /// The field's name in the `field:value` shorthand ("itemid").
    public static func shorthandName(_ field: BrickLink.LotField) -> String {
        Syntax.squashed(field.title)
    }

    /// Field names to suggest while typing `prefix` (the start of the last word).
    public static func fieldSuggestions(for prefix: String) -> [BrickLink.LotField] {
        let prefix = prefix.lowercased()
        guard !prefix.isEmpty else { return [] }
        return BrickLink.LotField.allCases.filter {
            $0.isFilterable && ($0.title.lowercased().hasPrefix(prefix) || Syntax.squashed($0.title).hasPrefix(prefix))
        }
    }

    enum Syntax {
        struct Word {
            var text: String
            var isQuoted: Bool
        }

        static var anyFieldName: String { String(localized: "Any") }

        /// Words: `"quoted"`, `'quoted'` or unquoted runs without spaces.
        static func words(in string: String) -> [Word] {
            let regex = /"([^"]*)"|'([^']*)'|(\S+)/
            return string.matches(of: regex).map { match in
                if let quoted = match.output.1 ?? match.output.2 { Word(text: String(quoted), isQuoted: true) } else {
                    Word(text: String(match.output.3 ?? ""), isQuoted: false)
                }
            }
        }

        static func quoted(_ string: String) -> String {
            string.isEmpty || string.contains(" ") ? "\"\(string)\"" : string
        }

        static func squashed(_ string: String) -> String {
            string.lowercased().filter { !$0.isWhitespace && $0 != "." }
        }

        // MARK: Tokens

        /// (words, symbols) per comparison, as in `standardComparisonTokens`.
        static var comparisonTokens: [(Comparison, words: [String], symbols: [String])] {
            [
                (.is, words(String(localized: "is,equals")), ["=", "==", "==="]),
                (.isNot, words(String(localized: "is not,doesn't equal,does not equal")),
                 ["!=", "=!", "!==", "==!", "<>"]),
                (.less, words(String(localized: "less than")), ["<"]),
                (.lessEqual, words(String(localized: "less equal than")), ["<=", "=<"]),
                (.greater, words(String(localized: "greater than")), [">"]),
                (.greaterEqual, words(String(localized: "greater equal than")), [">=", "=>"]),
                (.matches, words(String(localized: "contains,matches")), ["~", "~=", "=~"]),
                (.doesNotMatch, words(String(localized: "doesn't contain,does not contain,doesn't match,does not match")),
                 ["!~", "~!", "!~=", "!=~"]),
                (.startsWith, words(String(localized: "starts with,begins with")), ["^", "^=", "=^"]),
                (.doesNotStartWith, words(String(localized: "doesn't start with,does not start with,doesn't begin with,does not begin with")),
                 ["!^", "^!=", "!=^"]),
                (.endsWith, words(String(localized: "ends with")), ["$", "$=", "=$"]),
                (.doesNotEndWith, words(String(localized: "doesn't end with,does not end with")),
                 ["!$", "$!=", "!=$"]),
            ]
        }

        private static func words(_ list: String) -> [String] {
            list.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        }

        static func label(for comparison: Comparison) -> String {
            guard let token = comparisonTokens.first(where: { $0.0 == comparison }) else { return "" }
            switch comparison {
            case .less, .lessEqual, .greater, .greaterEqual: return token.symbols[0]
            default: return token.words.first ?? token.symbols[0]
            }
        }

        static func combination(_ word: String) -> Combination? {
            switch word.lowercased() {
            case String(localized: "and").lowercased(), "&", "&&": .and
            case String(localized: "or").lowercased(), "|", "||": .or
            default: nil
            }
        }

        /// The longest field name (possibly several words) starting at word `i`.
        static func field(at i: Int, in words: [Word]) -> (BrickLink.LotField?, Int)? {
            if words[i].isQuoted {
                // "Item ID"
                let name = words[i].text.lowercased()
                if name == anyFieldName.lowercased() { return (nil, 1) }
                return BrickLink.LotField.allCases.first { $0.isFilterable && $0.title.lowercased() == name }.map { ($0, 1) }
            }
            var names: [(BrickLink.LotField?, [String])] = BrickLink.LotField.allCases.filter(\.isFilterable).map {
                ($0, $0.title.lowercased().split(separator: " ").map(String.init))
            }
            names += BrickLink.LotField.allCases.filter(\.isFilterable).map { ($0, [squashed($0.title)]) }
            names.append((nil, [anyFieldName.lowercased()]))
            return longestMatch(at: i, in: words, names)
        }

        static func comparison(at i: Int, in words: [Word]) -> (Comparison, Int)? {
            let names = comparisonTokens.flatMap { token in
                (token.words + token.symbols).map { (token.0, $0.lowercased().split(separator: " ").map(String.init)) }
            }
            return longestMatch(at: i, in: words, names)
        }

        private static func longestMatch<T>(at i: Int, in words: [Word], _ names: [(T, [String])]) -> (T, Int)? {
            var best: (T, Int)?
            for (value, parts) in names where parts.count > (best?.1 ?? 0) && i + parts.count <= words.count {
                let candidate = words[i ..< i + parts.count]
                if candidate.allSatisfy({ !$0.isQuoted }),
                   zip(candidate, parts).allSatisfy({ $0.text.lowercased() == $1 }) {
                    best = (value, parts.count)
                }
            }
            return best
        }

        /// The longest comparison symbol `word` starts with, and the rest.
        static func symbolPrefix(of word: String) -> (Comparison, String)? {
            var best: (Comparison, String)?
            for token in comparisonTokens {
                for symbol in token.symbols where word.hasPrefix(symbol) && symbol.count > (best.map { word.count - $0.1.count } ?? 0) {
                    best = (token.0, String(word.dropFirst(symbol.count)))
                }
            }
            return best
        }

        /// `color:blue`, `qty>=5`, `color:` — a field name glued to `:` (contains) or a comparison symbol.
        static func splitShorthand(_ word: Word) -> (field: BrickLink.LotField?, comparison: Comparison, value: String?)? {
            guard !word.isQuoted else { return nil }
            let lower = word.text.lowercased()
            var names: [(BrickLink.LotField?, String)] = BrickLink.LotField.allCases.filter(\.isFilterable).map { ($0, squashed($0.title)) }
            names += shorthandAliases
            names.append((nil, anyFieldName.lowercased()))
            for (field, name) in names.sorted(by: { $0.1.count > $1.1.count }) where lower.hasPrefix(name) {
                let rest = String(word.text.dropFirst(name.count))
                if rest.hasPrefix(":") {
                    let value = String(rest.dropFirst())
                    return (field, .matches, value.isEmpty ? nil : value)
                }
                if let (comparison, value) = symbolPrefix(of: rest) {
                    return (field, comparison, value.isEmpty ? nil : value)
                }
            }
            return nil
        }

        /// Short names for common fields in the `field:value` shorthand.
        static let shorthandAliases: [(BrickLink.LotField?, String)] = [
            (.quantity, "qty"), (.itemID, "id"), (.description, "name"), (.condition, "cond"), (.itemType, "type"),
        ]
    }
}
