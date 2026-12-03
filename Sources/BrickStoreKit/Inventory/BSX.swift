import Foundation

extension BrickLink {
    public enum InventoryFormatError: Error, CustomStringConvertible {
        case notBrickStoreXML(root: String)
        case missingInventory
        case unexpectedElement(String, expected: String)
        case multipleCurrencies
        case notBrickLinkXML(root: String, expected: String)

        public var description: String {
            switch self {
            case let .notBrickStoreXML(root): "Expected BrickStoreXML as root element, but got: \(root)"
            case .missingInventory: "Not a valid BrickStoreXML file"
            case let .unexpectedElement(name, expected): "Expected \(expected) element, but got: \(name)"
            case .multipleCurrencies: "Multiple currencies in one XML file are not supported."
            case let .notBrickLinkXML(root, expected): "Expected \(expected) as root element, but got: \(root)"
            }
        }
    }

    /// How a parse went: lots that couldn't be resolved, or were fixed up via the changelog.
    public struct ParseReport: Hashable, Sendable {
        public var invalidLotCount = 0
        public var fixedLotCount = 0
        public init() {}

        mutating func count(_ result: ResolveResult) {
            switch result {
            case .failed: invalidLotCount += 1
            case .changelog: fixedLotCount += 1
            case .direct: break
            }
        }
    }
}

// MARK: - Reading

extension BrickLink.Inventory {
    /// Reads a BrickStore (`.bsx`) file.
    ///
    /// - Parameters:
    ///   - database: resolves item/color ids; without one every lot stays `incomplete` (but is
    ///     still written back unchanged).
    ///   - creationDate: the file's modification date, used to apply catalog changes to files that
    ///     predate `BrickLinkChangelogId`.
    public init(bsx data: Data, database: BrickLink.Database?, creationDate: Date? = nil) throws {
        var report = BrickLink.ParseReport()
        try self.init(bsx: data, database: database, creationDate: creationDate, report: &report)
    }

    public init(bsx data: Data, database: BrickLink.Database?, creationDate: Date? = nil,
                report: inout BrickLink.ParseReport) throws {
        let root = try XMLReader.parse(data)
        guard root.name == "BrickStoreXML" || root.name == "BrickStockXML" else {
            throw BrickLink.InventoryFormatError.notBrickStoreXML(root: root.name)
        }
        guard let inventory = root.elements.first(where: { $0.name == "Inventory" }) else {
            throw BrickLink.InventoryFormatError.missingInventory
        }

        self.init()
        let currency = inventory[attribute: "Currency"] ?? ""
        currencyCode = currency.isEmpty ? "USD" : currency
        isLegacyCurrency = currency.isEmpty
        guiState = root.elements.filter { $0.name == "GuiState" }
        recordedPurpose = inventory[attribute: "Purpose"].flatMap(BrickLink.InventoryPurpose.init(rawValue:))
        let changelogID = UInt32(inventory[attribute: "BrickLinkChangelogId"]?.trimmed ?? "") ?? 0

        var lots: [BrickLink.Lot] = []
        var bases: [BrickLink.Lot.ID: BrickLink.Lot] = [:]
        for element in inventory.elements {
            guard element.name == "Item" else {
                throw BrickLink.InventoryFormatError.unexpectedElement(element.name, expected: "Item")
            }
            var lot = BrickLink.Lot()
            lot.incomplete = BrickLink.Incomplete()
            var pending = BSXPending()
            var baseValues: [(name: String, value: String)]?
            for field in element.elements {
                if field.name == "DifferenceBaseValues" {
                    baseValues = field.attributes
                } else {
                    BSXField.apply(field.name, field.text, to: &lot, pending: &pending)
                }
            }
            pending.finish(&lot)
            let original = lot.incomplete

            if let database {
                report.count(database.resolve(&lot, changelogID: changelogID, creationDate: creationDate))
            }

            // Pre-2021.x files stored only the original quantity and price.
            if baseValues == nil, pending.origQty != nil || pending.origPrice != nil {
                var legacy: [(name: String, value: String)] = []
                if let q = pending.origQty { legacy.append(("Qty", String(q))) }
                if let p = pending.origPrice { legacy.append(("Price", String(format: "%.3f", p))) }
                baseValues = legacy
            }

            var base = lot
            if let baseValues, !baseValues.isEmpty {
                base.incomplete = original
                var basePending = BSXPending()
                for (name, value) in baseValues { BSXField.apply(name, value, to: &base, pending: &basePending) }
                basePending.finish(&base)
                if lot.item != nil, lot.color != nil, base.incomplete == original {
                    base.incomplete = nil // same references: skip resolving them again
                } else if let database {
                    database.resolve(&base, changelogID: changelogID, creationDate: creationDate)
                }
            }
            bases[lot.id] = base
            lots.append(lot)
        }
        self.lots = lots
        self.differenceBase = bases
    }

    /// Reads a `.bsx` file and remembers its URL.
    public init(contentsOfBSX url: URL, database: BrickLink.Database?, report: inout BrickLink.ParseReport) throws {
        let data = try Data(contentsOf: url)
        let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        try self.init(bsx: data, database: database, creationDate: modified, report: &report)
        fileURL = url
    }
}

/// Fields that depend on others, applied once the whole element is read.
struct BSXPending {
    var totalWeight: Double?
    var origQty: Int?
    var origPrice: Double?

    func finish(_ lot: inout BrickLink.Lot) {
        if let totalWeight { lot.totalWeight = finite(totalWeight) }
    }
}

/// The per-tag readers of `DocumentIO::parseBsxInventory`, shared by item elements and
/// `DifferenceBaseValues` attributes.
enum BSXField {
    static func apply(_ tag: String, _ v: String, to lot: inout BrickLink.Lot, pending: inout BSXPending) {
        func incomplete(_ edit: (inout BrickLink.Incomplete) -> Void) {
            var inc = lot.incomplete ?? BrickLink.Incomplete()
            edit(&inc)
            lot.incomplete = inc
        }
        switch tag {
        case "ItemID": incomplete { $0.itemID = v }
        case "ColorID": incomplete { $0.colorID = v.uint32 }
        case "CategoryID": incomplete { $0.categoryID = v.uint32 }
        case "ItemTypeID": incomplete { $0.itemTypeID = v.count == 1 ? v.first : nil }
        case "ItemName": incomplete { $0.itemName = v }
        case "ColorName": incomplete { $0.colorName = v }
        case "CategoryName": incomplete { $0.categoryName = v }
        case "ItemTypeName": incomplete { $0.itemTypeName = v }
        case "Price": lot.price = finite(v.double)
        case "Bulk": lot.bulkQuantity = v.int
        case "Qty": lot.quantity = v.int
        case "Have": lot.have = v.int
        case "Sale": lot.sale = v.int
        case "Comments": lot.comments = v
        case "Remarks": lot.remarks = v
        case "TQ1": lot.tierPrices[0].quantity = v.int
        case "TQ2": lot.tierPrices[1].quantity = v.int
        case "TQ3": lot.tierPrices[2].quantity = v.int
        case "TP1": lot.tierPrices[0].price = finite(v.double)
        case "TP2": lot.tierPrices[1].price = finite(v.double)
        case "TP3": lot.tierPrices[2].price = finite(v.double)
        case "LotID": lot.lotID = v.uint32
        case "Retain": lot.retain = v.isEmpty || v == "Y"
        case "Reserved": lot.reserved = v
        case "TotalWeight": pending.totalWeight = v.double
        case "Cost": lot.cost = finite(v.double)
        case "Condition": lot.condition = v == "N" ? .new : v == "X" ? .any : .used
        case "SubCondition":
            // 'M' for sealed is historic: BrickLink called it 'MISB'.
            lot.subCondition = switch v { case "C": .complete; case "I": .incomplete; case "M": .sealed; default: .none }
        case "Status":
            lot.status = switch v { case "X": .exclude; case "E": .extra; default: .include }
        case "Stockroom":
            lot.stockroom = switch v { case "A", "": .a; case "B": .b; case "C": .c; default: .none }
        case "MarkerText": lot.markerText = v
        case "MarkerColor": lot.markerColor = BrickLink.RGBA(hex: v)
        case "DateAdded": if !v.isEmpty { lot.dateAdded = ISODate.parse(v) }
        case "DateLastSold": if !v.isEmpty { lot.dateLastSold = ISODate.parse(v) }
        case "OrigPrice": pending.origPrice = finite(v.double)
        case "OrigQty": pending.origQty = v.int
        default: break
        }
    }
}

// MARK: - Writing

extension BrickLink.Inventory {
    /// Writes a BrickStore (`.bsx`) file, byte-compatible with the desktop app.
    ///
    /// - Parameter changelogID: the catalog's `latestChangelogID`, so a later load can apply
    ///   catalog changes made after this save. 0 omits it (BrickStore always writes it).
    public func bsxData(changelogID: UInt32) -> Data {
        var xml = XMLWriter(indent: 1)
        xml.startDocument()
        xml.startElement("BrickStoreXML")
        var inventoryAttributes = [(name: "Currency", value: isLegacyCurrency ? "USD" : currencyCode)]
        if changelogID != 0 { inventoryAttributes.append(("BrickLinkChangelogId", String(changelogID))) }
        // BrickStore Swift only; the desktop app ignores it.
        if let recordedPurpose { inventoryAttributes.append(("Purpose", recordedPurpose.rawValue)) }
        xml.startElement("Inventory", attributes: inventoryAttributes)

        for lot in lots {
            let base = differenceBase(for: lot)
            var baseValues: [(name: String, value: String)] = []
            xml.startElement("Item")

            /// Writes `tag` unless it's optional and at its default; records the base value if it differs.
            func field<V: Equatable>(_ tag: String, _ get: (BrickLink.Lot) -> V, _ string: (V) -> String,
                                     default def: V? = nil, constant: Bool = false, emptyElement: Bool = false) {
                let v = get(lot)
                if def == nil || v != def {
                    if emptyElement { xml.emptyElement(tag) } else { xml.textElement(tag, string(v)) }
                }
                if !constant {
                    let bv = get(base)
                    if v != bv { baseValues.append((tag, string(bv))) }
                }
            }
            let int: (Int) -> String = { String($0) }
            let currency: (Double) -> String = { String(format: "%.3f", finite($0)) }
            let string: (String) -> String = { $0 }

            field("ItemID", \.itemID, string)
            field("ItemTypeID", \.itemTypeID, { c in
                c.flatMap { $0.asciiValue.map { (0x20 ..< 0x7f).contains($0) } == true ? String($0) : nil } ?? ""
            })
            field("ColorID", \.colorID, { String($0) })
            field("ItemName", \.itemName, string, constant: true)
            field("ItemTypeName", \.itemTypeName, string, constant: true)
            field("ColorName", \.colorName, string, constant: true)
            field("CategoryID", \.categoryID, { String($0) }, constant: true)
            field("CategoryName", \.categoryName, string, constant: true)
            field("Status", \.status, { switch $0 { case .include: "I"; case .exclude: "X"; case .extra: "E" } })
            field("Qty", \.quantity, int)
            field("Have", \.have, int, default: 0) // BrickStore Swift only; the desktop app skips it
            field("Price", \.price, currency)
            field("Condition", \.condition, { switch $0 { case .new: "N"; case .used: "U"; case .any: "X" } })
            field("SubCondition", \.subCondition, {
                switch $0 { case .incomplete: "I"; case .complete: "C"; case .sealed: "M"; case .none: "N" }
            }, default: BrickLink.SubCondition.none)
            field("Bulk", \.bulkQuantity, int, default: 1)
            field("Sale", \.sale, int, default: 0)
            field("Cost", \.cost, currency, default: 0)
            field("Comments", \.comments, string, default: "")
            field("Remarks", \.remarks, string, default: "")
            field("Reserved", \.reserved, string, default: "")
            field("LotID", \.lotID, { String($0) }, default: 0)
            for i in 0 ..< 3 {
                field("TQ\(i + 1)", { $0.tierPrices[i].quantity }, int, default: 0)
                field("TP\(i + 1)", { $0.tierPrices[i].price }, currency, default: 0)
            }
            field("Retain", \.retain, { $0 ? "Y" : "N" }, default: false, emptyElement: true)
            field("Stockroom", \.stockroom, {
                switch $0 { case .a: "A"; case .b: "B"; case .c: "C"; case .none: "N" }
            }, default: BrickLink.Stockroom.none)
            if lot.hasCustomWeight {
                field("TotalWeight", \.totalWeight, { String(format: "%.4f", finite($0)) })
            }
            if !lot.markerText.isEmpty { field("MarkerText", \.markerText, string, constant: true) }
            if let color = lot.markerColor { xml.textElement("MarkerColor", color.hexName) }
            if let date = lot.dateAdded { xml.textElement("DateAdded", ISODate.string(date)) }
            if let date = lot.dateLastSold { xml.textElement("DateLastSold", ISODate.string(date)) }

            if !baseValues.isEmpty { xml.emptyElement("DifferenceBaseValues", attributes: baseValues) }
            xml.endElement() // Item
        }
        xml.endElement() // Inventory

        if guiState.isEmpty {
            xml.emptyElement("GuiState", attributes: [("Application", "BrickStore"), ("Version", "2")])
        } else {
            for state in guiState { xml.write(state) }
        }
        xml.endDocument()
        return Data(xml.output.utf8)
    }

    /// Atomically writes a `.bsx` file and remembers its URL.
    public mutating func writeBSX(to url: URL, changelogID: UInt32) throws {
        try bsxData(changelogID: changelogID).write(to: url, options: .atomic)
        fileURL = url
    }
}

// MARK: - Value parsing helpers (QString::toInt and friends: 0 when invalid)

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
    var int: Int { Int(trimmed) ?? 0 }
    var uint32: UInt32 { UInt32(trimmed) ?? 0 }
    var double: Double { Double(trimmed) ?? 0 }
}

extension BrickLink.RGBA {
    /// `QColor(const QString &)` for `#RGB`, `#RRGGBB` and `#AARRGGBB`.
    init?(hex: String) {
        guard hex.first == "#" else { return nil }
        let digits = Array(hex.dropFirst())
        guard digits.allSatisfy(\.isHexDigit) else { return nil }
        let values = digits.map { UInt8($0.hexDigitValue!) }
        switch values.count {
        case 3: self.init(red: values[0] * 17, green: values[1] * 17, blue: values[2] * 17, alpha: 255)
        case 6: self.init(red: values[0] << 4 | values[1], green: values[2] << 4 | values[3], blue: values[4] << 4 | values[5], alpha: 255)
        case 8: self.init(red: values[2] << 4 | values[3], green: values[4] << 4 | values[5], blue: values[6] << 4 | values[7],
                          alpha: values[0] << 4 | values[1])
        default: return nil
        }
    }

    /// `QColor::name()`: `#rrggbb`.
    var hexName: String { String(format: "#%02x%02x%02x", red, green, blue) }
}

/// `Qt::ISODate` date-times: written as UTC `yyyy-MM-ddTHH:mm:ssZ`; read with optional seconds,
/// fraction and zone (local time if none).
enum ISODate {
    static func string(_ date: Date) -> String {
        date.formatted(Date.ISO8601FormatStyle(timeZone: .gmt))
    }

    static func parse(_ s: String) -> Date? {
        let pattern = /^(\d{4})-(\d{2})-(\d{2})(?:[T ](\d{2}):(\d{2})(?::(\d{2})(?:[.,](\d+))?)?)?\s*(Z|[+-]\d{2}(?::?\d{2})?)?$/
        guard let m = s.trimmed.wholeMatch(of: pattern) else { return nil }
        var c = DateComponents()
        c.year = Int(m.1); c.month = Int(m.2); c.day = Int(m.3)
        c.hour = m.4.flatMap { Int($0) } ?? 0
        c.minute = m.5.flatMap { Int($0) } ?? 0
        c.second = m.6.flatMap { Int($0) } ?? 0
        if let fraction = m.7 { c.nanosecond = Int((Double("0." + fraction) ?? 0) * 1e9) }
        var calendar = Calendar(identifier: .gregorian)
        if let zone = m.8 {
            if zone == "Z" {
                calendar.timeZone = .gmt
            } else {
                let sign = zone.first == "-" ? -1 : 1
                let digits = zone.dropFirst().filter(\.isNumber)
                let hours = Int(digits.prefix(2)) ?? 0, minutes = Int(digits.dropFirst(2)) ?? 0
                calendar.timeZone = TimeZone(secondsFromGMT: sign * (hours * 3600 + minutes * 60)) ?? .gmt
            }
        } else {
            calendar.timeZone = .current
        }
        return calendar.date(from: c)
    }
}
