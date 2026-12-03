import Foundation

extension BrickLink {
    public enum ItemOrder: String, CaseIterable, Hashable, Sendable {
        case id, name, yearReleased
    }

    /// What the catalog browser shows (`ItemModel`'s filters). Text terms all have to match the start of
    /// a word in the item id, name or alternate ids (`String.containsWordPrefix`): `"quoted phrases"`, `-excluded`, and a part color code also
    /// finds its item (in that color).
    public struct ItemQuery: Hashable, Sendable {
        public var text: String
        public var itemTypeIndex: Int?
        /// Matches the main and the additional categories of an item.
        public var categoryIndex: Int?
        /// Only items known in this color (colorless items only for "(Not Applicable)").
        public var colorIndex: Int?
        /// Only items released in or after this year (`ItemModel::setFilterYearRange`); items without a year are excluded.
        public var minYear: Int?
        /// Only items last produced in or before this year; items without a year are excluded.
        public var maxYear: Int?
        public var requiresInventory: Bool
        public var order: ItemOrder

        public init(text: String = "", itemTypeIndex: Int? = nil, categoryIndex: Int? = nil, colorIndex: Int? = nil,
                    minYear: Int? = nil, maxYear: Int? = nil, requiresInventory: Bool = false, order: ItemOrder = .id) {
            self.text = text
            self.itemTypeIndex = itemTypeIndex
            self.categoryIndex = categoryIndex
            self.colorIndex = colorIndex
            self.minYear = minYear
            self.maxYear = maxYear
            self.requiresInventory = requiresInventory
            self.order = order
        }
    }

    public struct ItemSearchResult: Sendable {
        /// Matching items in `order`, exact id and part color code matches first.
        public var items: [Item]
        /// The color of items found by their part color code, keyed by item index.
        public var pccColorIndexes: [Int: Int]
    }

    struct SearchTerm: Equatable {
        var text: [UInt8] // folded UTF-8
        var negated = false
    }

    /// An in-memory search index over the catalog: one folded "id name alternate-ids" string per item,
    /// plus part color codes. Building it takes a moment (do it off the main actor, once per catalog);
    /// searches scan it linearly, which takes a few milliseconds for the whole catalog.
    public final class CatalogIndex: Sendable {
        public let database: Database
        let text: [UInt8]
        let offsets: [UInt32]   // items.count + 1
        let idLengths: [UInt8]
        let nameLengths: [UInt16]
        /// Part color code → item index << 12 | color index.
        let pccs: [UInt32: UInt32]

        public init(database: Database) {
            let count = database.itemRecords.count
            var text: [UInt8] = [], offsets: [UInt32] = [], idLengths: [UInt8] = [], nameLengths: [UInt16] = []
            var pccs: [UInt32: UInt32] = [:]
            text.reserveCapacity(count * 48)
            offsets.reserveCapacity(count + 1)
            idLengths.reserveCapacity(count)
            nameLengths.reserveCapacity(count)
            for index in 0 ..< count {
                let item = Item(database: database, index: index)
                offsets.append(UInt32(text.count))
                let id = Self.fold(item.id), name = Self.fold(item.name)
                let idLength = min(id.count, 255), nameLength = min(name.count, Int(UInt16.max))
                text += id.prefix(idLength)
                text.append(0x20)
                text += name.prefix(nameLength)
                let alternates = item.alternateIDs
                if !alternates.isEmpty {
                    text.append(0x20)
                    text += Self.fold(alternates)
                }
                idLengths.append(UInt8(idLength))
                nameLengths.append(UInt16(nameLength))
                for pcc in item.pccs { pccs[pcc.code] = UInt32(index) << 12 | UInt32(pcc.colorIndex) }
            }
            offsets.append(UInt32(text.count))
            self.database = database
            self.text = text
            self.offsets = offsets
            self.idLengths = idLengths
            self.nameLengths = nameLengths
            self.pccs = pccs
        }

        /// The item and color for a part color code (the number printed on LEGO parts).
        public func partColorCode(_ code: UInt32) -> (item: Item, color: Color)? {
            guard let packed = pccs[code] else { return nil }
            return (database.items[Int(packed >> 12)], database.colors[Int(packed & 0xfff)])
        }

        /// The matching items, or `nil` if the task was cancelled while searching.
        public func search(_ query: ItemQuery) -> ItemSearchResult? {
            let terms = Self.parseTerms(query.text)
            var pccHits: [Int: Int] = [:]
            for term in terms where !term.negated && term.text.allSatisfy({ (0x30 ... 0x39).contains($0) }) {
                if let code = UInt32(String(decoding: term.text, as: UTF8.self)), code != 0, let packed = pccs[code] {
                    pccHits[Int(packed >> 12)] = Int(packed & 0xfff)
                }
            }
            let colorIsNotApplicable = query.colorIndex.map { database.colors[$0].id == 0 } ?? false
            let typeHasColors = database.itemTypes.map(\.hasColors)

            var matches: [Int32] = []
            var cancelled = false
            text.withUnsafeBufferPointer { buffer in
                let base = buffer.baseAddress!
                for index in 0 ..< database.itemRecords.count {
                    if index & 0x3fff == 0, Task.isCancelled { cancelled = true; return }
                    let record = database.itemRecords[index]
                    if let type = query.itemTypeIndex, Int(record.itemTypeIndex) != type { continue }
                    if query.minYear != nil || query.maxYear != nil {
                        guard record.yearFrom != 0 else { continue }
                        let released = Int(record.yearFrom) + 1900
                        let lastProduced = (record.yearTo == 0 ? Int(record.yearFrom) : Int(record.yearTo)) + 1900
                        if let minYear = query.minYear, released < minYear { continue }
                        if let maxYear = query.maxYear, lastProduced > maxYear { continue }
                    }
                    if pccHits[index] == nil {
                        let start = Int(offsets[index]), length = Int(offsets[index + 1]) - start
                        var matched = true
                        for term in terms {
                            let found = term.text.withUnsafeBytes { t in
                                WordSearch.contains(base + start, length: length, term: t)
                            }
                            if found == term.negated { matched = false; break }
                        }
                        guard matched else { continue }
                    }
                    let item = Item(database: database, index: index)
                    if let category = query.categoryIndex, !item.categoryIndexes.contains(UInt16(category)) { continue }
                    if query.requiresInventory, item.consistsOf.isEmpty { continue }
                    if let color = query.colorIndex {
                        let hasColors = record.itemTypeIndex != 0xf && typeHasColors[Int(record.itemTypeIndex)]
                        if hasColors ? !item.knownColorIndexes.contains(UInt16(color)) : !colorIsNotApplicable { continue }
                    }
                    matches.append(Int32(index))
                }
            }
            if cancelled { return nil }

            sort(&matches, by: query.order)
            // Exact id and part color code matches first.
            let exactIDs = terms.filter { !$0.negated }.map(\.text)
            if !exactIDs.isEmpty || !pccHits.isEmpty {
                var first: [Int32] = [], rest: [Int32] = []
                for index in matches {
                    if pccHits[Int(index)] != nil || exactIDs.contains(where: { idEquals(Int(index), $0) }) {
                        first.append(index)
                    } else {
                        rest.append(index)
                    }
                }
                matches = first + rest
            }
            return ItemSearchResult(items: matches.map { Item(database: database, index: Int($0)) }, pccColorIndexes: pccHits)
        }

        private func idEquals(_ index: Int, _ term: [UInt8]) -> Bool {
            let start = Int(offsets[index]), length = Int(idLengths[index])
            return length == term.count && text[start ..< start + length].elementsEqual(term)
        }

        private func sort(_ matches: inout [Int32], by order: ItemOrder) {
            let records = database.itemRecords
            text.withUnsafeBufferPointer { buffer in
                let base = buffer.baseAddress!
                func id(_ i: Int) -> (UnsafePointer<UInt8>, Int) { (base + Int(offsets[i]), Int(idLengths[i])) }
                func name(_ i: Int) -> (UnsafePointer<UInt8>, Int) { (base + Int(offsets[i]) + Int(idLengths[i]) + 1, Int(nameLengths[i])) }
                func byID(_ a: Int, _ b: Int) -> Bool {
                    let c = naturalCompare(id(a), id(b))
                    return c != 0 ? c < 0 : records[a].itemTypeIndex < records[b].itemTypeIndex
                }
                switch order {
                case .id:
                    matches.sort { byID(Int($0), Int($1)) }
                case .name:
                    matches.sort { a, b in
                        let c = naturalCompare(name(Int(a)), name(Int(b)))
                        return c != 0 ? c < 0 : byID(Int(a), Int(b))
                    }
                case .yearReleased:
                    // Newest first; items without a year last.
                    matches.sort { a, b in
                        let ya = records[Int(a)].yearFrom, yb = records[Int(b)].yearFrom
                        return ya != yb ? ya > yb : byID(Int(a), Int(b))
                    }
                }
            }
        }

        // MARK: Text

        /// Lowercased and without diacritics, with an ASCII fast path (nearly all catalog names).
        static func fold(_ s: String) -> [UInt8] {
            var utf8 = Array(s.utf8)
            if utf8.allSatisfy({ $0 < 0x80 }) {
                for i in utf8.indices where (0x41 ... 0x5a).contains(utf8[i]) { utf8[i] |= 0x20 }
                return utf8
            }
            return Array(s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).utf8)
        }

        /// `ItemModel::setFilterText`: whitespace-separated terms, `-` excludes, `"…"` groups words,
        /// and a single character is always literal.
        static func parseTerms(_ text: String) -> [SearchTerm] {
            var terms: [SearchTerm] = []
            var quoted: String?, quotedNegated = false
            for word in text.split(whereSeparator: \.isWhitespace).map(String.init) {
                if let open = quoted {
                    let phrase = open + " " + word
                    if phrase.hasSuffix("\"") {
                        terms.append(SearchTerm(text: fold(String(phrase.dropLast())), negated: quotedNegated))
                        quoted = nil
                    } else {
                        quoted = phrase
                    }
                } else if word.count == 1 {
                    terms.append(SearchTerm(text: fold(word)))
                } else {
                    let negated = word.hasPrefix("-")
                    let term = negated ? String(word.dropFirst()) : word
                    let opens = term.hasPrefix("\""), closes = term.count > 1 && term.hasSuffix("\"")
                    if opens, !closes {
                        quoted = String(term.dropFirst())
                        quotedNegated = negated
                    } else if opens {
                        let inner = String(term.dropFirst().dropLast())
                        if !inner.isEmpty { terms.append(SearchTerm(text: fold(inner), negated: negated)) }
                    } else if !term.isEmpty {
                        terms.append(SearchTerm(text: fold(term), negated: negated))
                    }
                }
            }
            if let quoted, !quoted.isEmpty { terms.append(SearchTerm(text: fold(quoted), negated: quotedNegated)) }
            return terms
        }
    }
}

/// Compares byte strings with digit runs by numeric value (`Utility::naturalCompare`): `3001` < `30010`, `2` < `10`.
func naturalCompare(_ a: (UnsafePointer<UInt8>, Int), _ b: (UnsafePointer<UInt8>, Int)) -> Int {
    let (pa, la) = a, (pb, lb) = b
    func isDigit(_ c: UInt8) -> Bool { c &- 0x30 < 10 }
    var i = 0, j = 0
    while i < la, j < lb {
        let ca = pa[i], cb = pb[j]
        if isDigit(ca), isDigit(cb) {
            var si = i, sj = j
            while si < la, pa[si] == 0x30 { si += 1 }
            while sj < lb, pb[sj] == 0x30 { sj += 1 }
            var ei = si, ej = sj
            while ei < la, isDigit(pa[ei]) { ei += 1 }
            while ej < lb, isDigit(pb[ej]) { ej += 1 }
            if ei - si != ej - sj { return (ei - si) - (ej - sj) }
            let c = memcmp(pa + si, pb + sj, ei - si)
            if c != 0 { return Int(c) }
            i = ei; j = ej
        } else {
            if ca != cb { return Int(ca) - Int(cb) }
            i += 1; j += 1
        }
    }
    return (la - i) - (lb - j)
}

// MARK: - Colors

extension BrickLink {
    public enum ColorOrder: String, CaseIterable, Hashable, Sendable {
        case name, hue, popularity
    }
}

extension BrickLink.Item {
    /// The color a lot of this item gets for `preferred`: "(Not Applicable)" for colorless item
    /// types, else `preferred`, falling back to the default color when `preferred` is colorless.
    public func lotColor(preferring preferred: BrickLink.Color?) -> BrickLink.Color? {
        guard itemType?.hasColors == true else { return database.color(id: 0) }
        if let preferred, preferred.id != 0 { return preferred }
        return defaultColor ?? knownColors.first ?? preferred
    }
}

extension BrickLink.Color {
    /// HSV hue (0…360, -1 for grays), saturation and value (0…1), like `QColor::getHsv`.
    public var hsv: (hue: Double, saturation: Double, value: Double) {
        guard let rgb else { return (-1, 0, 0) }
        let r = Double(rgb.red) / 255, g = Double(rgb.green) / 255, b = Double(rgb.blue) / 255
        let maximum = max(r, g, b), minimum = min(r, g, b), delta = maximum - minimum
        guard delta > 0 else { return (-1, 0, maximum) }
        var hue: Double
        if maximum == r { hue = (g - b) / delta } else if maximum == g { hue = 2 + (b - r) / delta } else { hue = 4 + (r - g) / delta }
        hue *= 60
        if hue < 0 { hue += 360 }
        return (hue, delta / maximum, maximum)
    }
}

extension Sequence<BrickLink.Color> {
    /// Sorted for a color picker: by name, by hue (then saturation and value, as BrickStore), or most popular first.
    public func sorted(by order: BrickLink.ColorOrder) -> [BrickLink.Color] {
        switch order {
        case .name:
            return sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        case .hue:
            return map { ($0, $0.hsv) }.sorted { a, b in
                if a.1.hue != b.1.hue { return a.1.hue < b.1.hue }
                if a.1.saturation != b.1.saturation { return a.1.saturation < b.1.saturation }
                return a.1.value < b.1.value
            }.map(\.0)
        case .popularity:
            return sorted { $0.popularity != $1.popularity ? $0.popularity > $1.popularity : $0.name < $1.name }
        }
    }
}
