import Foundation

extension BrickLink {
    /// How one field is combined when lots are consolidated or fields are copied between lots
    /// (`DocumentModel::MergeMode`).
    public enum MergeMode: Int, CaseIterable, Hashable, Sendable {
        /// Leave the destination's value alone.
        case ignore
        /// Take the source's value.
        case copy
        /// Take the source's value only where the destination has none (0 or empty).
        case merge
        /// Quantity-weighted average (prices and cost).
        case mergeAverage
        /// Treat the texts as tags split by `FieldMergeModes.separator` and add the missing ones (comments and remarks).
        case mergeText
    }

    /// The merge mode per field. Fields without an entry are ignored.
    public struct FieldMergeModes: Hashable, Sendable {
        public var modes: [LotField: MergeMode]
        /// Joins `.mergeText` tags, e.g. the storage locations of consolidated lots ("A01, B02").
        public var separator = BrickLink.Lot.defaultTagSeparator
        /// How weighted-average prices are rounded, in `currencyCode`'s minor unit; nil leaves them as averaged.
        public var rounding: PricingStrategy.Rounding?
        public var currencyCode = "USD"

        public init(_ modes: [LotField: MergeMode] = [:]) {
            self.modes = modes.filter { $0.value != .ignore && Self.possibleModes(for: $0.key).contains($0.value) }
        }

        /// `mode` for every mergeable field, stepping down to the next mode a field supports
        /// (`createFieldMergeModes`): `.mergeText` → `.mergeAverage` → `.merge` → `.copy`.
        public init(_ mode: MergeMode) {
            var modes: [LotField: MergeMode] = [:]
            if mode != .ignore {
                for field in LotField.allCases {
                    let possible = Self.possibleModes(for: field)
                    if let best = possible.filter({ $0.rawValue <= mode.rawValue }).max(by: { $0.rawValue < $1.rawValue }) {
                        modes[field] = best
                    }
                }
            }
            self.modes = modes
        }

        public subscript(field: LotField) -> MergeMode {
            get { modes[field] ?? .ignore }
            set { modes[field] = newValue == .ignore ? nil : newValue }
        }

        public var isEmpty: Bool { modes.isEmpty }

        /// The modes a field supports besides `.ignore` (`possibleMergeModesForField`).
        public static func possibleModes(for field: LotField) -> [MergeMode] {
            switch field {
            case .price, .cost, .tierP1, .tierP2, .tierP3: [.copy, .merge, .mergeAverage]
            case .quantity, .have, .bulk, .sale, .reserved: [.copy, .merge]
            case .comments, .remarks: [.copy, .merge, .mergeText]
            case .retain, .stockroom: [.copy]
            default: []
            }
        }
    }
}

extension BrickLink.Lot {
    /// Same item, color and condition, both complete, and both excluded or not
    /// (`DocumentModel::canLotsBeMerged`).
    public func canBeMerged(with other: BrickLink.Lot) -> Bool {
        id != other.id && incomplete == nil && other.incomplete == nil
            && item != nil && item == other.item && color == other.color
            && condition == other.condition && subCondition == other.subCondition
            && (status == .exclude) == (other.status == .exclude)
    }

    /// Merges `other`'s fields into this lot (`DocumentModel::mergeLotFields`). Quantities are not
    /// added here; consolidation does that separately. Returns whether anything changed.
    @discardableResult
    public mutating func merge(_ other: BrickLink.Lot, modes: BrickLink.FieldMergeModes) -> Bool {
        guard canBeMerged(with: other), !modes.isEmpty else { return false }
        var changed = false
        let fromQuantity = abs(other.quantity), toQuantity = abs(quantity)

        func number(_ field: BrickLink.LotField, _ keyPath: WritableKeyPath<BrickLink.Lot, Double>) {
            switch modes[field] {
            case .ignore, .mergeText: return
            case .copy: self[keyPath: keyPath] = other[keyPath: keyPath]
            case .merge:
                guard other[keyPath: keyPath] != 0, self[keyPath: keyPath] == 0 else { return }
                self[keyPath: keyPath] = other[keyPath: keyPath]
            case .mergeAverage:
                let (f, t) = fromQuantity == 0 && toQuantity == 0 ? (1.0, 1.0) : (Double(fromQuantity), Double(toQuantity))
                let average = (self[keyPath: keyPath] * t + other[keyPath: keyPath] * f) / (t + f)
                let rounded = modes.rounding?.round(average, currencyCode: modes.currencyCode) ?? 0
                self[keyPath: keyPath] = rounded > 0 ? rounded : average
            }
            changed = true
        }
        func value<V: Equatable>(_ field: BrickLink.LotField, _ keyPath: WritableKeyPath<BrickLink.Lot, V>, default empty: V) {
            switch modes[field] {
            case .copy:
                self[keyPath: keyPath] = other[keyPath: keyPath]
                changed = true
            case .merge, .mergeAverage, .mergeText:
                guard other[keyPath: keyPath] != empty, self[keyPath: keyPath] == empty else { return }
                self[keyPath: keyPath] = other[keyPath: keyPath]
                changed = true
            case .ignore: return
            }
        }
        func text(_ field: BrickLink.LotField, _ keyPath: WritableKeyPath<BrickLink.Lot, String>) {
            guard modes[field] == .mergeText else { return value(field, keyPath, default: "") }
            let merged = BrickLink.Lot.mergeTags(other[keyPath: keyPath], into: self[keyPath: keyPath], separator: modes.separator)
            if let merged {
                self[keyPath: keyPath] = merged
                changed = true
            }
        }

        number(.price, \.price)
        number(.cost, \.cost)
        number(.tierP1, \.tierPrices[0].price)
        number(.tierP2, \.tierPrices[1].price)
        number(.tierP3, \.tierPrices[2].price)
        value(.quantity, \.quantity, default: 0)
        value(.have, \.have, default: 0)
        value(.bulk, \.bulkQuantity, default: 0)
        value(.sale, \.sale, default: 0)
        text(.comments, \.comments)
        text(.remarks, \.remarks)
        value(.reserved, \.reserved, default: "")
        value(.retain, \.retain, default: false)
        value(.stockroom, \.stockroom, default: .none)
        // Not ideal, but right for most cases (as upstream).
        if other.dateAdded != nil, dateAdded == nil { dateAdded = other.dateAdded; changed = true }
        if other.dateLastSold != nil, dateLastSold == nil { dateLastSold = other.dateLastSold; changed = true }
        return changed
    }

    /// What consolidation joins remarks and comments with unless told otherwise.
    public static let defaultTagSeparator = ", "

    /// `MergeText`: adds the tags of `tags` missing from `text`, joined by `separator`. `nil` = nothing to change.
    static func mergeTags(_ tags: String, into text: String, separator: String = " ") -> String? {
        let existing = Self.tags(in: text, separator: separator)
        let missing = Self.tags(in: tags, separator: separator).filter { !existing.contains($0) }
        guard !missing.isEmpty else { return nil }
        return (existing + missing).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
            .joined(separator: separator)
    }

    /// The tags in `text`: split by `separator` (ignoring the whitespace around it; any whitespace if it's only
    /// whitespace), trimmed, empty ones dropped.
    public static func tags(in text: String, separator: String) -> [String] {
        let trimmed = separator.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts: [Substring] = trimmed.isEmpty ? text.split(whereSeparator: \.isWhitespace) : text.split(separator: trimmed)
        return parts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    /// The storage locations in the remarks: a consolidated lot can be in several ("A01, B02").
    public func locations(separator: String = defaultTagSeparator) -> [String] {
        Self.tags(in: remarks, separator: separator).reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
    }

    /// Renames one of the lot's `locations` in its remarks (merging with `newName` if it's already there), joined with
    /// `separator`. Returns whether the remarks changed.
    @discardableResult
    public mutating func renameLocation(_ location: String, to newName: String, separator: String = defaultTagSeparator) -> Bool {
        let locations = locations(separator: separator)
        guard locations.contains(location), location != newName else { return false }
        remarks = locations.map { $0 == location ? newName : $0 }
            .reduce(into: [String]()) { if !$1.isEmpty, !$0.contains($1) { $0.append($1) } }
            .joined(separator: separator)
        return true
    }

    /// Moves the lot to `destination` ("" = no location): from `source` if it's one of its `locations` (keeping the
    /// others), else out of all of them. Returns whether the remarks changed.
    @discardableResult
    public mutating func moveLocation(from source: String?, to destination: String,
                                      separator: String = defaultTagSeparator) -> Bool {
        let locations = locations(separator: separator)
        let moved = (source.map { !$0.isEmpty && locations.contains($0) } ?? false
            ? locations.map { $0 == source ? destination : $0 } : [destination])
            .reduce(into: [String]()) { if !$1.isEmpty, !$0.contains($1) { $0.append($1) } }
        guard moved != locations else { return false }
        remarks = moved.joined(separator: separator)
        return true
    }

    /// Removes every whole-word occurrence of `tag` and simplifies the whitespace (`removeRemarks`).
    static func removeTag(_ tag: String, from text: String) -> String {
        guard !text.isEmpty, !tag.isEmpty else { return text }
        let removed = text.replacing(String.wordRegex(tag), with: "")
        return removed.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

extension String {
    /// `\b<escaped needle>\b`, like the `QRegularExpression`s upstream builds.
    static func wordRegex(_ needle: String) -> Regex<AnyRegexOutput> {
        let escaped = NSRegularExpression.escapedPattern(for: needle)
        // The pattern is escaped, so it always compiles.
        return try! Regex("\\b" + escaped + "\\b").wordBoundaryKind(.simple)
    }

    func containsWord(_ word: String) -> Bool { contains(Self.wordRegex(word)) }
}
