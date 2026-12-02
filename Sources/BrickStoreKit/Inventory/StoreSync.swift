import Foundation

extension BrickLink.Inventory {
    /// What `sync(withStore:)` did.
    public struct StoreSyncReport: Hashable, Sendable {
        /// Changed or added lots whose values BrickLink now has: they no longer count as changed.
        public var synced = 0
        /// Changed or added lots BrickLink doesn't have (yet): they stay changed.
        public var pending = 0
        /// Lots that took BrickLink's newer values (sales, edits made elsewhere).
        public var updatedFromStore = 0
        /// Lots in the store that weren't here.
        public var addedFromStore = 0
        /// Unchanged lots that are gone from the store.
        public var removedFromStore = 0
        /// Lots edited here and on BrickLink differently, or edited here and deleted on BrickLink
        /// (see `Inventory.conflicts`).
        public var conflicts = 0
        /// The lots that were updated or added from the store, to show them.
        public var changedOnBrickLink: Set<BrickLink.Lot.ID> = []

        /// Lots BrickLink changed, added or removed.
        public var storeChanges: Int { updatedFromStore + addedFromStore + removedFromStore }

        public init() {}
    }

    /// Why a lot needs a look after `sync(withStore:)`.
    public struct MergeConflict: Hashable, Sendable {
        /// Fields edited here and on BrickLink to different values. The local value was kept; BrickLink's
        /// is the difference base, so uploading overwrites it and `useStoreValues(for:)` takes it.
        public var fields: Set<BrickLink.LotField>
        /// Edited here but deleted from the store on BrickLink (sold out or removed). The lot keeps its
        /// edits; `keepAsNewLots(_:)` makes it a lot for the next mass upload, or remove it.
        public var isRemovedFromStore: Bool

        public init(fields: Set<BrickLink.LotField> = [], isRemovedFromStore: Bool = false) {
            self.fields = fields
            self.isRemovedFromStore = isRemovedFromStore
        }
    }

    /// The lot's merge conflict, without fields that no longer differ from BrickLink's values (edited
    /// back, or resolved). `nil` if there's nothing left.
    public func conflict(for lot: BrickLink.Lot) -> MergeConflict? {
        guard var conflict = conflicts[lot.id], let base = differenceBase[lot.id] else { return nil }
        let row = Row(lot: lot, index: 0, base: base)
        conflict.fields = conflict.fields.filter { row.isChanged($0) }
        conflict.isRemovedFromStore = conflict.isRemovedFromStore && lot.lotID != 0
        return conflict.fields.isEmpty && !conflict.isRemovedFromStore ? nil : conflict
    }

    /// Lots with a merge conflict.
    public var conflictedLots: [BrickLink.Lot] { conflicts.isEmpty ? [] : lots.filter { conflict(for: $0) != nil } }

    /// Takes BrickLink's values for the conflicting fields of `ids`.
    public mutating func useStoreValues(for ids: Set<BrickLink.Lot.ID>) {
        for index in lots.indices where ids.contains(lots[index].id) {
            let id = lots[index].id
            guard let conflict = conflict(for: lots[index]), let base = differenceBase[id] else { continue }
            for field in StoreField.allCases where !conflict.fields.isDisjoint(with: field.lotFields) {
                Self.take(field, from: base, into: &lots[index])
            }
            conflicts[id]?.fields = []
            if conflicts[id]?.isRemovedFromStore != true { conflicts[id] = nil }
        }
    }

    /// Turns lots deleted on BrickLink into lots to upload again (added, without a store lot id).
    public mutating func keepAsNewLots(_ ids: Set<BrickLink.Lot.ID>) {
        for index in lots.indices where ids.contains(lots[index].id) && conflict(for: lots[index])?.isRemovedFromStore == true {
            let id = lots[index].id
            lots[index].lotID = 0
            differenceBase[id] = nil
            conflicts[id] = nil
        }
    }

    /// Merges a fresh download of the store into this working copy, three ways: the difference base is
    /// what both sides started from, lots match by store lot id. Nothing is ever discarded silently.
    ///
    /// - Per field, a change on one side wins: sales and edits made on BrickLink apply, local edits stay.
    ///   The same change on both sides (an upload that landed) stops counting as changed.
    /// - Quantities merge as changes (the mass update is relative): +5 here and 2 sold there is +3.
    /// - Other fields changed on both sides to different values keep the local value and are flagged
    ///   (`conflicts`).
    /// - The store lot becomes the base, so what's left changed is exactly what an upload would send.
    /// - A lot gone from the store is removed unless it was edited here (and not meant to go, quantity ≤ 0):
    ///   then it stays, flagged.
    /// - An added lot is synced when the store has a new lot with the same values (a mass upload).
    ///
    /// Local-only values (status, marker, custom weight, part-out flags) are kept.
    @discardableResult
    public mutating func sync(withStore store: BrickLink.Inventory) -> StoreSyncReport {
        var report = StoreSyncReport()
        let localLotIDs = Set(lots.filter { differenceBase[$0.id] != nil }.map(\.lotID))
        var remote: [UInt32: BrickLink.Lot] = [:]
        var newInStore: [BrickLink.Lot] = []
        for lot in store.lots {
            if lot.lotID != 0, localLotIDs.contains(lot.lotID) {
                if remote[lot.lotID] == nil { remote[lot.lotID] = lot }
            } else {
                newInStore.append(lot)
            }
        }

        var result: [BrickLink.Lot] = []
        var base: [BrickLink.Lot.ID: BrickLink.Lot] = [:]
        var newConflicts: [BrickLink.Lot.ID: MergeConflict] = [:]
        /// Keeps a lot as it is, with its base and any conflict it still has.
        func keep(_ lot: BrickLink.Lot, base oldBase: BrickLink.Lot?) {
            result.append(lot)
            base[lot.id] = oldBase
            if let conflict = conflict(for: lot) { newConflicts[lot.id] = conflict }
        }

        for lot in lots {
            guard let oldBase = differenceBase[lot.id] else {
                // Added here: did a mass upload create it?
                if lot.status != .exclude,
                   let i = newInStore.firstIndex(where: { Self.changedStoreFields(lot, $0).isEmpty }) {
                    let storeLot = newInStore.remove(at: i)
                    let merged = Self.merging(store: storeLot, into: lot)
                    result.append(merged)
                    base[merged.id] = merged
                    report.synced += 1
                } else {
                    keep(lot, base: nil)
                    if lot.status != .exclude { report.pending += 1 }
                }
                continue
            }
            let wasChanged = isChanged(lot)
            guard lot.lotID != 0 else {
                // Not a store lot: nothing to compare with.
                keep(lot, base: oldBase)
                if wasChanged { report.pending += 1 }
                continue
            }
            guard let storeLot = remote.removeValue(forKey: lot.lotID) else {
                // Gone from the store: sold out, deleted by the upload or elsewhere.
                if wasChanged, lot.quantity > 0 {
                    keep(lot, base: oldBase)
                    newConflicts[lot.id, default: MergeConflict()].isRemovedFromStore = true
                    report.pending += 1
                    report.conflicts += 1
                } else if wasChanged {
                    report.synced += 1
                } else {
                    report.removedFromStore += 1
                }
                continue
            }

            let (merged, conflictFields) = Self.merge(local: lot, base: oldBase, store: storeLot)
            let newBase = Self.merging(store: storeLot, into: lot)
            result.append(merged)
            base[merged.id] = newBase

            // New conflicts, plus earlier ones BrickLink still disagrees with.
            var fields = Set(conflictFields.flatMap(\.lotFields))
            if let earlier = conflicts[lot.id]?.fields {
                let row = Row(lot: merged, index: 0, base: newBase)
                fields.formUnion(earlier.filter { row.isChanged($0) })
            }
            if !fields.isEmpty {
                newConflicts[lot.id] = MergeConflict(fields: fields)
                report.conflicts += 1
            }
            if !Self.changedStoreFields(lot, merged).isEmpty {
                report.updatedFromStore += 1
                report.changedOnBrickLink.insert(lot.id)
            }
            if Self.isChanged(merged, base: newBase) {
                report.pending += 1
            } else if wasChanged {
                report.synced += 1
            }
        }
        for lot in newInStore {
            result.append(lot)
            base[lot.id] = lot
            report.addedFromStore += 1
            report.changedOnBrickLink.insert(lot.id)
        }
        lots = result
        differenceBase = base
        conflicts = newConflicts
        return report
    }

    /// One store lot's three-way merge: the merged values and the fields that conflict (local kept).
    static func merge(local: BrickLink.Lot, base: BrickLink.Lot, store: BrickLink.Lot) -> (BrickLink.Lot, Set<StoreField>) {
        var merged = local
        var conflicts = Set<StoreField>()
        let localChanges = changedStoreFields(base, local)
        let differences = changedStoreFields(local, store)
        for field in StoreField.allCases where differences.contains(field) && changedStoreFields(base, store).contains(field) {
            if !localChanges.contains(field) {
                take(field, from: store, into: &merged)
            } else if field == .quantity {
                // Both changed it: apply both changes. Selling more than is left (or deleting the lot here,
                // ≤ 0) ends at 0, which deletes the lot on upload.
                merged.quantity = max(store.quantity + local.quantity - base.quantity, min(0, local.quantity))
            } else {
                conflicts.insert(field)
            }
        }
        // Kept by BrickLink, not uploaded.
        merged.reserved = store.reserved
        merged.dateAdded = store.dateAdded
        merged.dateLastSold = store.dateLastSold
        return (merged, conflicts)
    }

    static func take(_ field: StoreField, from source: BrickLink.Lot, into lot: inout BrickLink.Lot) {
        switch field {
        case .item, .color:
            if source.incomplete != nil || lot.incomplete != nil {
                // Unresolved references travel together.
                lot.item = source.item
                lot.color = source.color
                lot.incomplete = source.incomplete
            } else if field == .item {
                lot.item = source.item
            } else {
                lot.color = source.color
            }
        case .condition: lot.condition = source.condition
        case .subCondition: lot.subCondition = source.subCondition
        case .quantity: lot.quantity = source.quantity
        case .bulk: lot.bulkQuantity = source.bulkQuantity
        case .price: lot.price = source.price
        case .tierPrices: lot.tierPrices = source.tierPrices
        case .sale: lot.sale = source.sale
        case .cost: lot.cost = source.cost
        case .comments: lot.comments = source.comments
        case .remarks: lot.remarks = source.remarks
        case .retain: lot.retain = source.retain
        case .stockroom: lot.stockroom = source.stockroom
        }
    }

    /// Values BrickLink stores for a lot, as uploaded by a mass update or mass upload.
    enum StoreField: CaseIterable, Hashable {
        case item, color, condition, subCondition, quantity, bulk, price, tierPrices, sale, cost
        case comments, remarks, retain, stockroom

        /// The table columns showing it.
        var lotFields: [BrickLink.LotField] {
            switch self {
            case .item: [.itemID]
            case .color: [.color]
            case .condition, .subCondition: [.condition]
            case .quantity: [.quantity]
            case .bulk: [.bulk]
            case .price: [.price]
            case .tierPrices: [.tierQ1, .tierP1, .tierQ2, .tierP2, .tierQ3, .tierP3]
            case .sale: [.sale]
            case .cost: [.cost]
            case .comments: [.comments]
            case .remarks: [.remarks]
            case .retain: [.retain]
            case .stockroom: [.stockroom]
            }
        }
    }

    static func changedStoreFields(_ a: BrickLink.Lot, _ b: BrickLink.Lot) -> Set<StoreField> {
        Set(StoreField.allCases.filter { field in
            switch field {
            // By id, so unresolved (incomplete) lots compare too.
            case .item: a.itemTypeID != b.itemTypeID || a.itemID != b.itemID
            case .color: a.colorID != b.colorID
            case .condition: a.condition != b.condition
            case .subCondition: a.subCondition != b.subCondition
            case .quantity: a.quantity != b.quantity
            case .bulk: a.bulkQuantity != b.bulkQuantity
            case .price: !fuzzyEqual(a.price, b.price)
            case .tierPrices: a.tierPrices.map(\.quantity) != b.tierPrices.map(\.quantity)
                || zip(a.tierPrices, b.tierPrices).contains { !fuzzyEqual($0.price, $1.price) }
            case .sale: a.sale != b.sale
            case .cost: !fuzzyEqual(a.cost, b.cost)
            case .comments: a.comments != b.comments
            case .remarks: a.remarks != b.remarks
            case .retain: a.retain != b.retain
            case .stockroom: a.stockroom != b.stockroom
            }
        })
    }

    /// The store's lot under the local lot's identity and local-only values.
    static func merging(store: BrickLink.Lot, into lot: BrickLink.Lot) -> BrickLink.Lot {
        var merged = store
        merged.id = lot.id
        merged.status = lot.status
        merged.markerText = lot.markerText
        merged.markerColor = lot.markerColor
        merged.customWeight = lot.customWeight
        merged.alternate = lot.alternate
        merged.alternateID = lot.alternateID
        merged.counterPart = lot.counterPart
        return merged
    }
}
