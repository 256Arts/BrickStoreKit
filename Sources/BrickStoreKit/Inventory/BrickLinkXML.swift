import Foundation

/// BrickLink's XML formats: mass upload, mass update and wanted lists (`BrickLink::IO`).
extension BrickLink {
    public enum XMLSource: Sendable {
        /// A file the user picked: an inventory or a wanted list (`MAXPRICE`/`MINQTY` honored).
        case plainOrWanted
        case plain
        case wanted
        /// An order's items (root `ORDER`, `ORDERBATCH` becomes the marker text).
        case order
        /// A store inventory download (`DATEADDED`/`DATELASTSOLD` in BrickLink's EST).
        case store
    }

    public struct XMLImport: Sendable {
        public var lots: [Lot]
        /// From `BASECURRENCYCODE`; USD if the file doesn't say.
        public var currencyCode: String
        public var report: ParseReport
        /// What the lots look like they're for: store downloads and files with lot ids are a store's,
        /// wanted lists a build's, orders a purchase; anything else a collection.
        public var purpose = InventoryPurpose.collection

        /// The imported lots as a new inventory, every lot its own difference base.
        public var inventory: Inventory {
            var inventory = Inventory(lots: lots, currencyCode: currencyCode)
            inventory.recordedPurpose = purpose
            return inventory
        }
    }
}

/// Active API quirks: the database's, or all known ones without a database.
private func quirks(_ database: BrickLink.Database?) -> Set<BrickLink.APIQuirk> {
    database?.apiQuirks ?? Set(BrickLink.APIQuirk.allCases)
}

// BrickLink double-escapes '<' and '>' (but not '&') in some fields.
private func escapeLtGt(_ s: String, _ enabled: Bool) -> String {
    enabled ? s.replacing("<", with: "&lt;").replacing(">", with: "&gt;") : s
}

private func unescapeLtGt(_ s: String, _ enabled: Bool) -> String {
    enabled ? s.replacing("&lt;", with: "<").replacing("&gt;", with: ">") : s
}

private func currency(_ d: Double) -> String { String(format: "%.3f", finite(d)) }

private func subConditionCode(_ sc: BrickLink.SubCondition) -> String? {
    switch sc { case .incomplete: "I"; case .complete: "C"; case .sealed: "S"; case .none: nil }
}

private func stockroomCode(_ sr: BrickLink.Stockroom) -> String? {
    switch sr { case .a: "A"; case .b: "B"; case .c: "C"; case .none: nil }
}

// MARK: - Import

extension BrickLink {
    /// Parses BrickLink XML (`IO::fromBrickLinkXML`). Unknown items/colors stay `incomplete`.
    public static func importXML(_ data: Data, source: XMLSource = .plainOrWanted, database: Database?,
                                 creationDate: Date? = nil) throws -> XMLImport {
        try importXML(root: XMLReader.parse(data), source: source, database: database, creationDate: creationDate)
    }

    /// Imports an already parsed document (e.g. one `ORDER` element of an order download).
    static func importXML(root: XMLElementNode, source: XMLSource, database: Database?,
                          creationDate: Date? = nil) throws -> XMLImport {
        let q = quirks(database)
        let doubleEscapedComments = q.contains(.inventoryCommentsAreDoubleEscaped)
        let doubleEscapedRemarks = q.contains(.inventoryRemarksAreDoubleEscaped)
        // BrickLink's order XML writes quantities with thousands separators (1,752).
        let qtyHasComma = source == .order && q.contains(.orderQtyHasComma)
        let wanted = [.wanted, .plainOrWanted].contains(source)

        let rootName = source == .order ? "ORDER" : "INVENTORY"
        guard root.name == rootName else { throw InventoryFormatError.notBrickLinkXML(root: root.name, expected: rootName) }

        var result = XMLImport(lots: [], currencyCode: "", report: ParseReport())
        var hasWantedFields = false
        for element in root.elements where element.name == "ITEM" {
            var lot = Lot()
            // A wanted list item without a condition takes any.
            if source == .wanted { lot.condition = .any }
            var inc = Incomplete()
            inc.colorID = 0
            inc.categoryID = 0
            for field in element.elements {
                let v = field.text
                switch field.name {
                case "ITEMID": inc.itemID = v
                case "COLOR": inc.colorID = v.uint32
                case "CATEGORY": inc.categoryID = v.uint32
                case "ITEMTYPE": inc.itemTypeID = v.count == 1 ? v.first : nil
                // BrickLink's wanted-list download writes -1 for "no maximum".
                case "MAXPRICE": if wanted { lot.price = max(finite(v.double), 0); hasWantedFields = true }
                case "PRICE": lot.price = finite(v.double)
                case "BULK": lot.bulkQuantity = v.int
                case "MINQTY": if wanted { lot.quantity = v.replacing(",", with: "").int; hasWantedFields = true }
                case "QTYFILLED": if wanted { lot.have = v.replacing(",", with: "").int; hasWantedFields = true }
                case "QTY": lot.quantity = qtyHasComma ? v.replacing(",", with: "").int : v.int
                case "SALE": lot.sale = v.int
                case "DESCRIPTION": lot.comments = unescapeLtGt(v, doubleEscapedComments)
                case "REMARKS": lot.remarks = unescapeLtGt(v, doubleEscapedRemarks)
                case "TQ1": lot.tierPrices[0].quantity = v.int
                case "TQ2": lot.tierPrices[1].quantity = v.int
                case "TQ3": lot.tierPrices[2].quantity = v.int
                case "TP1": lot.tierPrices[0].price = finite(v.double)
                case "TP2": lot.tierPrices[1].price = finite(v.double)
                case "TP3": lot.tierPrices[2].price = finite(v.double)
                case "LOTID": lot.lotID = v.uint32
                case "RETAIN": lot.retain = v == "Y"
                case "BUYERUSERNAME": lot.reserved = v
                case "MYWEIGHT": lot.customWeight = finite(v.double)
                case "MYCOST": lot.cost = finite(v.double)
                case "CONDITION": lot.condition = v == "N" ? .new : (v == "U" || !wanted) ? .used : .any
                case "SUBCONDITION":
                    lot.subCondition = switch v { case "C": .complete; case "I": .incomplete; case "M", "S": .sealed; default: .none }
                case "STOCKROOM": if v == "Y", lot.stockroom == .none { lot.stockroom = .a }
                case "STOCKROOMID":
                    lot.stockroom = switch v { case "A", "": .a; case "B": .b; case "C": .c; default: .none }
                case "BASECURRENCYCODE":
                    if !v.isEmpty {
                        if result.currencyCode.isEmpty { result.currencyCode = v }
                        else if result.currencyCode != v { throw InventoryFormatError.multipleCurrencies }
                    }
                case "ORDERBATCH" where source == .order: lot.markerText = v
                case "DATEADDED" where source == .store: lot.dateAdded = ESTDate.parse(v)
                case "DATELASTSOLD" where source == .store: lot.dateLastSold = ESTDate.parse(v)
                default: break
                }
            }
            lot.incomplete = inc
            if let database {
                result.report.count(database.resolve(&lot, creationDate: creationDate))
            }
            result.lots.append(lot)
        }
        if result.currencyCode.isEmpty { result.currencyCode = "USD" }
        result.purpose = switch source {
        case .store: .store
        case .order: .purchase
        case .wanted: .build
        case .plain, .plainOrWanted:
            result.lots.contains { $0.lotID != 0 } ? .store : hasWantedFields ? .build : .collection
        }
        return result
    }
}

/// BrickLink's store dates: `M/d/yyyy h:mm:ss AM` in EST, or just `M/d/yyyy` (taken as UTC).
enum ESTDate {
    static func parse(_ v: String) -> Date? {
        let parts = v.split(whereSeparator: { $0 == "/" || $0 == ":" || $0 == " " }).map(String.init)
        var c = DateComponents()
        var calendar = Calendar(identifier: .gregorian)
        switch parts.count {
        case 7:
            c.month = parts[0].int; c.day = parts[1].int; c.year = parts[2].int
            c.hour = parts[3].int % 12 + (parts[6] == "PM" ? 12 : 0)
            c.minute = parts[4].int; c.second = parts[5].int
            calendar.timeZone = TimeZone(secondsFromGMT: -5 * 3600)!
        case 3:
            c.month = parts[0].int; c.day = parts[1].int; c.year = parts[2].int
            calendar.timeZone = .gmt
        default:
            return nil
        }
        return calendar.date(from: c)
    }
}

// MARK: - Export

extension Collection<BrickLink.Lot> {
    /// Lots BrickLink can take: resolved and not excluded.
    private var exportable: [BrickLink.Lot] { filter { $0.incomplete == nil && $0.status != .exclude } }

    /// BrickLink mass-upload XML (`IO::toBrickLinkXML`).
    public func brickLinkXML(database: BrickLink.Database?) -> String {
        BrickLink.inventoryXML(brickLinkXMLItems(database: database))
    }

    /// `brickLinkXML`'s `<ITEM>` elements, one per lot.
    func brickLinkXMLItems(database: BrickLink.Database?) -> [String] {
        let q = quirks(database)
        let doubleEscapedComments = q.contains(.inventoryCommentsAreDoubleEscaped)
        let doubleEscapedRemarks = q.contains(.inventoryRemarksAreDoubleEscaped)
        return exportable.map { lot in
            var xml = XMLWriter()
            xml.startElement("ITEM")
            xml.textElement("ITEMID", lot.itemID)
            xml.textElement("ITEMTYPE", lot.itemTypeID.map(String.init) ?? "")
            xml.textElement("COLOR", String(lot.colorID))
            xml.textElement("CATEGORY", String(lot.categoryID))
            xml.textElement("QTY", String(lot.quantity))
            xml.textElement("PRICE", currency(lot.price))
            xml.textElement("CONDITION", lot.condition == .new ? "N" : "U")
            if lot.bulkQuantity != 1 { xml.textElement("BULK", String(lot.bulkQuantity)) }
            if lot.sale != 0 { xml.textElement("SALE", String(lot.sale)) }
            if !lot.comments.isEmpty { xml.textElement("DESCRIPTION", escapeLtGt(lot.comments, doubleEscapedComments)) }
            if !lot.remarks.isEmpty { xml.textElement("REMARKS", escapeLtGt(lot.remarks, doubleEscapedRemarks)) }
            if lot.retain { xml.textElement("RETAIN", "Y") }
            if !lot.reserved.isEmpty { xml.textElement("BUYERUSERNAME", lot.reserved) }
            if !fuzzyIsNull(lot.cost) { xml.textElement("MYCOST", currency(lot.cost)) }
            if lot.hasCustomWeight { xml.textElement("MYWEIGHT", String(format: "%.4f", finite(lot.weight))) }
            if lot.tierPrices[0].quantity != 0 { writeTiers(lot, &xml) }
            if let sc = subConditionCode(lot.subCondition) { xml.textElement("SUBCONDITION", sc) }
            if let sr = stockroomCode(lot.stockroom) {
                xml.textElement("STOCKROOM", "Y")
                xml.textElement("STOCKROOMID", sr)
            }
            xml.endElement()
            return xml.output
        }
    }

    /// BrickLink wanted-list upload XML (`IO::toWantedListXML`). Remarks are always double-escaped.
    public func wantedListXML(wantedListID: String? = nil) -> String {
        BrickLink.inventoryXML(wantedListXMLItems(wantedListID: wantedListID))
    }

    /// `wantedListXML`'s `<ITEM>` elements, one per lot.
    func wantedListXMLItems(wantedListID: String? = nil) -> [String] {
        exportable.map { lot in
            var xml = XMLWriter()
            xml.startElement("ITEM")
            xml.textElement("ITEMID", lot.itemID)
            xml.textElement("ITEMTYPE", lot.itemTypeID.map(String.init) ?? "")
            xml.textElement("COLOR", String(lot.colorID))
            if lot.quantity != 0 { xml.textElement("MINQTY", String(lot.quantity)) }
            if lot.have != 0 { xml.textElement("QTYFILLED", String(lot.have)) }
            if !fuzzyIsNull(lot.price) { xml.textElement("MAXPRICE", currency(lot.price)) }
            if !lot.remarks.isEmpty { xml.textElement("REMARKS", escapeLtGt(lot.remarks, true)) }
            if lot.condition != .any { xml.textElement("CONDITION", lot.condition == .new ? "N" : "U") }
            if let wantedListID, !wantedListID.isEmpty { xml.textElement("WANTEDLISTID", wantedListID) }
            xml.endElement()
            return xml.output
        }
    }

    /// BrickLink "inventory request" XML for checking which of these lots a store has
    /// (`IO::toInventoryRequest`).
    public func inventoryRequestXML() -> String {
        var xml = XMLWriter()
        xml.startElement("INVENTORY")
        for lot in exportable {
            xml.startElement("ITEM")
            xml.textElement("ITEMID", lot.itemID)
            xml.textElement("ITEMTYPE", lot.itemTypeID.map(String.init) ?? "")
            xml.textElement("COLOR", String(lot.colorID))
            xml.textElement("QTY", String(lot.quantity))
            if lot.status == .extra { xml.textElement("EXTRA", "Y") }
            xml.endElement()
        }
        xml.endElement()
        return xml.output
    }
}

private func writeTiers(_ lot: BrickLink.Lot, _ xml: inout XMLWriter) {
    for i in 0 ..< 3 {
        xml.textElement("TQ\(i + 1)", String(lot.tierPrices[i].quantity))
        xml.textElement("TP\(i + 1)", currency(lot.tierPrices[i].price))
    }
}

/// `qFuzzyIsNull` for doubles.
func fuzzyIsNull(_ d: Double) -> Bool { abs(d) <= 0.000000000001 }

extension BrickLink.Inventory {
    /// BrickLink mass-update XML for the lots changed since their difference base
    /// (`IO::toBrickLinkUpdateXML`). Lots without a base (added since) are skipped — they need a
    /// mass upload. Weight changes are not sent: BrickStore shows total weight, BrickLink updates
    /// unit weight, and mixing them up is too easy.
    public func brickLinkUpdateXML(database: BrickLink.Database?) -> String {
        BrickLink.inventoryXML(brickLinkUpdateXMLItems(database: database))
    }

    /// `brickLinkUpdateXML`'s `<ITEM>` elements, one per changed lot.
    func brickLinkUpdateXMLItems(database: BrickLink.Database?) -> [String] {
        let q = quirks(database)
        let doubleEscapedComments = q.contains(.inventoryCommentsAreDoubleEscaped)
        let doubleEscapedRemarks = q.contains(.inventoryRemarksAreDoubleEscaped)
        let updates = lots.compactMap { lot -> String? in
            guard lot.incomplete == nil, lot.status != .exclude,
                  let base = differenceBase[lot.id], isChanged(lot) else { return nil }

            var xml = XMLWriter()
            xml.startElement("ITEM")
            xml.textElement("LOTID", String(lot.lotID))
            let qdiff = lot.quantity - base.quantity
            if qdiff != 0, lot.quantity > 0 {
                xml.textElement("QTY", (qdiff > 0 ? "+" : "") + String(qdiff))
            } else if qdiff != 0 {
                xml.emptyElement("DELETE")
            }
            if !fuzzyEqual(base.price, lot.price) { xml.textElement("PRICE", currency(lot.price)) }
            if !fuzzyEqual(base.cost, lot.cost) { xml.textElement("MYCOST", currency(lot.cost)) }
            if base.condition != lot.condition { xml.textElement("CONDITION", lot.condition == .new ? "N" : "U") }
            if base.bulkQuantity != lot.bulkQuantity { xml.textElement("BULK", String(lot.bulkQuantity)) }
            if base.sale != lot.sale { xml.textElement("SALE", String(lot.sale)) }
            if base.comments != lot.comments { xml.textElement("DESCRIPTION", escapeLtGt(lot.comments, doubleEscapedComments)) }
            if base.remarks != lot.remarks { xml.textElement("REMARKS", escapeLtGt(lot.remarks, doubleEscapedRemarks)) }
            if base.retain != lot.retain { xml.textElement("RETAIN", lot.retain ? "Y" : "N") }
            let tiersChanged = zip(base.tierPrices, lot.tierPrices).contains {
                $0.quantity != $1.quantity || !fuzzyEqual($0.price, $1.price)
            }
            if tiersChanged { writeTiers(lot, &xml) }
            if base.subCondition != lot.subCondition, let sc = subConditionCode(lot.subCondition) {
                xml.textElement("SUBCONDITION", sc)
            }
            if base.stockroom != lot.stockroom {
                let sr = stockroomCode(lot.stockroom)
                xml.textElement("STOCKROOM", sr != nil ? "Y" : "N")
                if let sr { xml.textElement("STOCKROOMID", sr) }
            }
            xml.endElement()
            return xml.output
        }
        // Lots removed here (deleted, or merged away by Consolidate) are deleted on BrickLink too.
        let deletions = removedStoreLots.map { base -> String in
            var xml = XMLWriter()
            xml.startElement("ITEM")
            xml.textElement("LOTID", String(base.lotID))
            xml.emptyElement("DELETE")
            xml.endElement()
            return xml.output
        }
        return updates + deletions
    }

    /// Store lots in the difference base that are no longer in the inventory.
    var removedStoreLots: [BrickLink.Lot] {
        let present = Set(lots.map(\.id))
        return differenceBase.values.filter {
            !present.contains($0.id) && $0.lotID != 0 && $0.incomplete == nil && $0.status != .exclude
        }.sorted { $0.lotID < $1.lotID }
    }
}

extension BrickLink {
    /// `<INVENTORY>` around `<ITEM>` elements, exactly as one `XMLWriter` pass would write it.
    static func inventoryXML(_ items: some Collection<String>) -> String {
        items.isEmpty ? "<INVENTORY/>" : "<INVENTORY>" + items.joined() + "</INVENTORY>"
    }
}
