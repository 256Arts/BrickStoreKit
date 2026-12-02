import Foundation

extension BrickLink {
    public enum ResolveResult: Sendable {
        /// Found as-is (or there was nothing to resolve).
        case direct
        /// Found after following the catalog changelog (renumbered item or merged color).
        case changelog
        /// Item and/or color unknown; the lot keeps its `Incomplete` data.
        case failed
    }
}

extension BrickLink.Database {
    /// Resolves a lot's `incomplete` item/color references against the catalog
    /// (`Core::resolveIncomplete`).
    ///
    /// Changelog entries newer than `changelogID` are applied; without one, entries newer than
    /// `creationDate`; without either, it's only used for ids the catalog no longer has. Failing
    /// that, items and colors are matched by name, and items by case-insensitive id.
    @discardableResult
    public func resolve(_ lot: inout BrickLink.Lot, changelogID: UInt32 = 0, creationDate: Date? = nil) -> BrickLink.ResolveResult {
        guard var inc = lot.incomplete else { return .direct }

        var typeCode: Character? = inc.itemTypeID
        if let first = inc.itemTypeName.first { typeCode = Character(first.uppercased()) }
        let itemTypeAndID = typeCode.map { String($0) + inc.itemID }
        var resolvedTypeAndID = itemTypeAndID
        let colorID = inc.colorID
        var resolvedColorID = colorID

        let tryItem = itemTypeAndID != nil && !inc.itemID.isEmpty
        let tryColor = colorID != BrickLink.Color.invalidID

        if changelogID != 0 || creationDate != nil {
            let day = creationDate.map { UInt32(clamping: Int(($0.timeIntervalSince1970 / 86_400).rounded(.down)) + 2_440_588) } ?? 0
            if tryItem, let id = itemTypeAndID { resolvedTypeAndID = applyItemChangelog(id, from: changelogID, julianDay: day) }
            if tryColor { resolvedColorID = applyColorChangelog(colorID, from: changelogID, julianDay: day) }
        }

        var item: BrickLink.Item?
        var color: BrickLink.Color?
        if tryItem, let id = resolvedTypeAndID, let type = id.first, id.count > 1 {
            item = self.item(typeID: type, id: String(id.dropFirst()))
        }
        if tryColor { color = self.color(id: resolvedColorID) }

        // An id the catalog no longer has can only mean what the changelog says it became, however
        // old the file claims to be (copies reset modification dates; imports have none). Ids that
        // still exist never get here, so a reused id is never renamed.
        if tryItem, item == nil, let id = itemTypeAndID {
            let renamed = applyItemChangelog(id, from: 0, julianDay: 0)
            if renamed != id, let type = renamed.first, renamed.count > 1,
               let found = self.item(typeID: type, id: String(renamed.dropFirst())) {
                item = found
                resolvedTypeAndID = renamed
            }
        }
        if tryColor, color == nil {
            let merged = applyColorChangelog(colorID, from: 0, julianDay: 0)
            if merged != colorID, let found = self.color(id: merged) {
                color = found
                resolvedColorID = merged
            }
        }

        if tryItem, item == nil, !inc.itemName.isEmpty, let found = items.first(where: { $0.name == inc.itemName }) {
            item = found
            resolvedTypeAndID = found.itemTypeAndID
        }
        if tryColor, color == nil, !inc.colorName.isEmpty, let found = colors.first(where: { $0.name == inc.colorName }) {
            color = found
            resolvedColorID = found.id
        }
        if tryItem, item == nil, inc.itemID != inc.itemID.lowercased(), let type = itemTypeAndID?.first, let code = type.asciiValue {
            let lower = inc.itemID.lowercased()
            if let found = items.first(where: { $0.itemType?.code == code && $0.id.lowercased() == lower }) {
                item = found
                resolvedTypeAndID = found.itemTypeAndID
            }
        }

        if let item { lot.item = item }
        if let color { lot.color = color }

        if (tryItem && lot.item == nil) || (tryColor && lot.color == nil) {
            if !(tryItem && lot.item == nil) {
                inc.itemID = ""
                inc.itemName = ""
                inc.itemTypeID = nil
                inc.itemTypeName = ""
                inc.categoryID = BrickLink.Category.invalidID
                inc.categoryName = ""
            }
            if !(tryColor && lot.color == nil) {
                inc.colorID = BrickLink.Color.invalidID
                inc.colorName = ""
            }
            lot.incomplete = inc
            return .failed
        }
        lot.incomplete = nil
        return resolvedTypeAndID != itemTypeAndID || resolvedColorID != colorID ? .changelog : .direct
    }

    /// Follows item renames strictly from older to newer entries, so cycles terminate.
    func applyItemChangelog(_ typeAndID: String, from changelogID: UInt32, julianDay: UInt32) -> String {
        var current = typeAndID, lastID = changelogID
        while true {
            let entries = itemChangelogEntries(from: current)
            guard let next = entries.first(where: { lastID != 0 ? $0.id > lastID : $0.julianDay > julianDay }) else { return current }
            lastID = next.id
            current = next.toItemTypeAndID
        }
    }

    func applyColorChangelog(_ colorID: UInt32, from changelogID: UInt32, julianDay: UInt32) -> UInt32 {
        var current = colorID, lastID = changelogID
        while true {
            let entries = colorChangelog.filter { $0.fromColorID == current }.sorted { $0.id < $1.id }
            guard let next = entries.first(where: { lastID != 0 ? $0.id > lastID : $0.julianDay > julianDay }) else { return current }
            lastID = next.id
            current = next.toColorID
        }
    }

    /// The changelog is sorted by (from type+id bytes, id), like BrickStore's `equal_range` lookup.
    func itemChangelogEntries(from typeAndID: String) -> ArraySlice<BrickLink.ItemChangeLogEntry> {
        let log = itemChangelog
        func less(_ e: BrickLink.ItemChangeLogEntry) -> Bool { e.fromItemTypeAndID.utf8.lexicographicallyPrecedes(typeAndID.utf8) }
        var lo = 0, hi = log.count
        while lo < hi { let mid = (lo + hi) / 2; if less(log[mid]) { lo = mid + 1 } else { hi = mid } }
        var end = lo
        while end < log.count, log[end].fromItemTypeAndID == typeAndID { end += 1 }
        return log[lo ..< end]
    }
}
