import Foundation

extension BrickLink {
    /// Imports lots from CSV/TSV text with a user-chosen column mapping (`CsvImport`,
    /// `CsvTokenizer`).
    public enum CSVImport {
        /// What a CSV column holds.
        public enum Field: CaseIterable, Hashable, Sendable {
            case ignore, itemID, itemType, colorID, colorName, pcc, condition, quantity, price, cost
            case bulk, sale, comments, remarks

            public var title: String {
                switch self {
                case .ignore: String(localized: "(ignore)")
                case .itemID: String(localized: "Item ID")
                case .itemType: String(localized: "Item Type")
                case .colorID: String(localized: "Color ID")
                case .colorName: String(localized: "Color Name")
                case .pcc: String(localized: "LEGO Element ID (PCC)")
                case .condition: String(localized: "Condition")
                case .quantity: String(localized: "Quantity")
                case .price: String(localized: "Price")
                case .cost: String(localized: "Cost")
                case .bulk: String(localized: "Bulk Quantity")
                case .sale: String(localized: "Sale Percent")
                case .comments: String(localized: "Comments")
                case .remarks: String(localized: "Remarks")
                }
            }
        }

        public struct Options: Hashable, Sendable {
            /// Decimal and grouping separators for numbers; plain `1.5` is always understood too.
            public var locale: Locale
            public var firstRowIsHeader: Bool
            /// Changelog cut-off for renumbered items (usually the file's modification date).
            public var creationDate: Date
            /// For rows without an item type column.
            public var defaultItemType: Character

            public init(locale: Locale = Locale(identifier: "en_US_POSIX"), firstRowIsHeader: Bool = true,
                        creationDate: Date = .now, defaultItemType: Character = "P") {
                self.locale = locale
                self.firstRowIsHeader = firstRowIsHeader
                self.creationDate = creationDate
                self.defaultItemType = defaultItemType
            }
        }

        public struct Table: Hashable, Sendable {
            public var rows: [[String]]
            /// Stopped at `maxRecords` with more text left.
            public var isTruncated = false
            /// The text ended inside a quoted field.
            public var hasUnterminatedQuote = false
        }

        /// Splits CSV text into records (RFC 4180 with any delimiter; `CsvTokenizer::tokenize`).
        /// Blank lines are skipped, a stray quote inside an unquoted field is kept, embedded CR LF in
        /// quoted fields becomes LF.
        public static func tokenize(_ text: String, delimiter: Character = ",", quote: Character = "\"",
                                    maxRecords: Int? = nil) -> Table {
            enum State { case fieldStart, unquoted, quoted, afterQuote }
            var table = Table(rows: [])
            var record: [String] = [], field = ""
            var hasContent = false
            var state = State.fieldStart

            func flushRecord() -> Bool {
                record.append(field)
                field = ""
                if hasContent { table.rows.append(record) }
                record = []
                hasContent = false
                state = .fieldStart
                return maxRecords.map { table.rows.count >= $0 } ?? false
            }

            // Swift treats "\r\n" as one Character, which is exactly one line end.
            var chars = text.makeIterator()
            var lookahead: Character? = chars.next()
            while let c = lookahead {
                lookahead = chars.next()
                let isEOL = c.isNewline
                switch state {
                case .fieldStart:
                    if c == quote { state = .quoted; hasContent = true }
                    else if c == delimiter { hasContent = true; record.append(field); field = "" }
                    else if isEOL {
                        if flushRecord() { table.isTruncated = lookahead != nil; return table }
                    } else { field.append(c); hasContent = true; state = .unquoted }
                case .unquoted:
                    if c == delimiter { record.append(field); field = ""; state = .fieldStart }
                    else if isEOL {
                        if flushRecord() { table.isTruncated = lookahead != nil; return table }
                    } else { field.append(c) }
                case .quoted:
                    if c == quote { state = .afterQuote }
                    else if c == "\r" || c == "\r\n" { field.append("\n") }
                    else { field.append(c) }
                case .afterQuote:
                    if c == quote { field.append(quote); state = .quoted }
                    else if c == delimiter { record.append(field); field = ""; state = .fieldStart }
                    else if isEOL {
                        if flushRecord() { table.isTruncated = lookahead != nil; return table }
                    } else { field.append(c); state = .unquoted }
                }
            }
            if state == .quoted { table.hasUnterminatedQuote = true }
            if hasContent || !field.isEmpty || !record.isEmpty { _ = flushRecord() }
            return table
        }

        /// A mapping guessed from header names (`CsvImportDialog::guessMapping`).
        public static func guessMapping(header: [String]) -> [Field] {
            header.map { cell in
                let s = cell.trimmingCharacters(in: .whitespaces).lowercased()
                func has(_ words: String...) -> Bool { words.contains { s.contains($0) } }
                if has("element", "pcc") { return .pcc }
                if has("type") { return .itemType }
                if has("colour", "color") { return has("id", "code") ? .colorID : .colorName }
                if has("part", "item", "design") { return .itemID }
                if has("cond") { return .condition }
                if has("qty", "quant", "amount", "count") { return .quantity }
                if has("price") { return .price }
                if has("cost") { return .cost }
                if has("bulk") { return .bulk }
                if has("sale") { return .sale }
                if has("comment") { return .comments }
                if has("remark", "note") { return .remarks }
                return .ignore
            }
        }

        /// Turns rows into lots. `mapping[c]` is the field of column `c`; rows that name no item are
        /// skipped. Unknown items stay incomplete (counted in the report).
        public static func lots(from rows: [[String]], mapping: [Field], options: Options = Options(),
                                database: Database?) -> (lots: [Lot], report: ParseReport) {
            var lots: [Lot] = []
            var report = ParseReport()
            let numbers = NumberFormatter()
            numbers.locale = options.locale
            numbers.numberStyle = .decimal
            func double(_ s: String) -> Double {
                finite(numbers.number(from: s)?.doubleValue ?? Double(s) ?? 0)
            }
            func int(_ s: String) -> Int {
                if let n = numbers.number(from: s), n.doubleValue == n.doubleValue.rounded() { return n.intValue }
                return Int(s) ?? 0
            }
            var pccs: [UInt32: (Item, Color)]?

            for row in rows.dropFirst(options.firstRowIsHeader ? 1 : 0) {
                var lot = Lot()
                var inc = Incomplete()
                inc.colorID = 0
                inc.categoryID = 0
                inc.itemTypeID = options.defaultItemType
                var hasIdentity = false

                for (cell, field) in zip(row, mapping) where field != .ignore {
                    let cell = cell.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !cell.isEmpty else { continue }
                    switch field {
                    case .ignore: break
                    case .itemID:
                        inc.itemID = cell
                        hasIdentity = true
                    case .itemType:
                        inc.itemTypeID = cell.first.map { Character($0.uppercased()) }
                    case .colorID:
                        inc.colorID = UInt32(cell) ?? 0
                    case .colorName:
                        if let color = database?.colors.first(where: { $0.name.caseInsensitiveCompare(cell) == .orderedSame }) {
                            inc.colorID = color.id
                        }
                    case .pcc:
                        hasIdentity = true
                        if let database, let code = UInt32(cell) {
                            if pccs == nil { pccs = database.partColorCodes() }
                            if let (item, color) = pccs?[code] {
                                inc.itemID = item.id
                                inc.colorID = color.id
                                inc.itemTypeID = "P"
                            }
                        }
                    case .condition: lot.condition = cell.uppercased().hasPrefix("N") ? .new : .used
                    case .quantity: lot.quantity = int(cell)
                    case .bulk: lot.bulkQuantity = int(cell)
                    case .sale: lot.sale = int(cell)
                    case .price: lot.price = max(0, double(cell))
                    case .cost: lot.cost = max(0, double(cell))
                    case .comments: lot.comments = cell
                    case .remarks: lot.remarks = cell
                    }
                }
                guard hasIdentity else { continue }
                lot.incomplete = inc
                if let database {
                    report.count(database.resolve(&lot, creationDate: options.creationDate))
                } else {
                    report.count(.failed)
                }
                lots.append(lot)
            }
            return (lots, report)
        }

        /// Parses CSV data (UTF-8, or UTF-16 with a BOM) into an inventory.
        public static func inventory(from data: Data, delimiter: Character = ",", mapping: [Field]? = nil,
                                     options: Options = Options(), database: Database?,
                                     currencyCode: String = "USD") -> (inventory: Inventory, report: ParseReport) {
            let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .utf16)
                ?? String(decoding: data, as: UTF8.self)
            let rows = tokenize(text, delimiter: delimiter).rows
            let mapping = mapping ?? guessMapping(header: rows.first ?? [])
            let (lots, report) = lots(from: rows, mapping: mapping, options: options, database: database)
            return (Inventory(lots: lots, currencyCode: currencyCode), report)
        }
    }
}

extension BrickLink.Database {
    /// The item and color for a LEGO element id (part color code), or `nil` (`Core::partColorCode`).
    /// Scans every item; use `partColorCodes()` for many lookups.
    public func partColorCode(_ code: UInt32) -> (item: BrickLink.Item, color: BrickLink.Color)? {
        for item in items {
            if let color = item.color(forPCC: code) { return (item, color) }
        }
        return nil
    }

    /// Every part color code (the first item wins, like `partColorCode`).
    public func partColorCodes() -> [UInt32: (BrickLink.Item, BrickLink.Color)] {
        var result: [UInt32: (BrickLink.Item, BrickLink.Color)] = [:]
        for item in items {
            for pcc in item.pccs where result[pcc.code] == nil && pcc.colorIndex < colors.count {
                result[pcc.code] = (item, colors[pcc.colorIndex])
            }
        }
        return result
    }
}
