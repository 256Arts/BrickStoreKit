import Foundation

extension BrickLink.Lot {
    /// Fields BrickLink would reject or that look wrong (`DocumentModel::updateLotFlags`). Excluded
    /// lots have no errors.
    public var errorFields: Set<BrickLink.LotField> {
        guard status != .exclude else { return [] }
        var errors: Set<BrickLink.LotField> = []
        if item == nil { errors.insert(.itemID) }
        if price <= 0 { errors.insert(.price) }
        if quantity <= 0 { errors.insert(.quantity) }
        if let color {
            if let itemType, color.id != 0, !itemType.hasColors { errors.insert(.color) }
        } else {
            errors.insert(.color)
        }
        let t = tierPrices
        if t[0].quantity != 0, t[0].price <= 0 || t[0].price >= price { errors.insert(.tierP1) }
        if t[1].quantity != 0, t[1].price <= 0 || t[1].price >= t[0].price { errors.insert(.tierP2) }
        if t[1].quantity != 0, t[1].quantity <= t[0].quantity { errors.insert(.tierQ2) }
        if t[2].quantity != 0, t[2].price <= 0 || t[2].price >= t[1].price { errors.insert(.tierP3) }
        if t[2].quantity != 0, t[2].quantity <= t[1].quantity { errors.insert(.tierQ3) }
        return errors
    }
}

extension BrickLink.Inventory.Row {
    /// Fields BrickLink would reject (see `Lot.errorFields`).
    public var errorFields: Set<BrickLink.LotField> { lot.errorFields }

    /// Editable store fields that differ from the difference base; empty for lots added since.
    /// Derived columns (totals, Orig/Diff, weights, dates, marker…) don't count, as upstream.
    public var differenceFields: Set<BrickLink.LotField> {
        guard let baseRow else { return [] }
        return Set(BrickLink.LotField.differenceFields.filter { !$0.hasSameValue(self, baseRow) })
    }

    /// Whether one field is in `differenceFields`, without comparing the others (cheap enough
    /// for every visible table cell).
    public func isChanged(_ field: BrickLink.LotField) -> Bool {
        guard BrickLink.LotField.differenceFieldSet.contains(field), let baseRow else { return false }
        return !field.hasSameValue(self, baseRow)
    }

    /// The difference base as a row, to read a field's original value (`field.displayText(baseRow)`);
    /// `nil` for lots added since.
    public var baseRow: Self? {
        base.map { Self(lot: $0, index: index, base: $0) }
    }
}

extension BrickLink.LotField {
    static let differenceFieldSet = Set(differenceFields)
    /// The fields `differenceFields` compares (everything but upstream's ignore mask).
    static let differenceFields: [Self] = allCases.filter {
        switch $0 {
        case .index, .status, .picture, .description, .quantityOrig, .quantityDiff, .priceOrig, .priceDiff, .total,
             .category, .itemType, .lotID, .weight, .totalWeight, .yearReleased, .marker, .dateAdded, .dateLastSold, .have:
            false
        default: true
        }
    }

    /// Compares the edit values of two rows (`dataForEditRole`).
    func hasSameValue(_ a: BrickLink.Inventory.Row, _ b: BrickLink.Inventory.Row) -> Bool {
        switch self {
        case .itemID: a.lot.itemTypeID == b.lot.itemTypeID && a.lot.itemID == b.lot.itemID
        case .color: a.lot.colorID == b.lot.colorID
        case .condition: a.lot.condition == b.lot.condition && a.lot.subCondition == b.lot.subCondition
        default:
            switch kind {
            case .text: text(a) == text(b)
            case .enumeration: enumValue(a) == enumValue(b)
            case .date: date(a) == date(b)
            case .integer, .currency, .weight: number(a) == number(b)
            case .picture: true
            }
        }
    }
}
