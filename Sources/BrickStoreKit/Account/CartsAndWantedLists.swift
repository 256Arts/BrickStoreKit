import Foundation

extension BrickLink {
    /// The shopping cart for one store (`BrickLink::Cart`). Its lots are fetched separately.
    public struct Cart: Identifiable, Hashable, Sendable {
        /// BrickLink's seller id (`sid`).
        public var id: Int { sellerID }
        public var sellerID: Int
        public var sellerName = ""
        public var storeName = ""
        public var domestic = false
        public var lastUpdated: Day?
        public var total = 0.0
        public var currencyCode = ""
        public var lotCount = 0
        public var itemCount = 0
        public var countryCode = ""

        public init(sellerID: Int) { self.sellerID = sellerID }

        /// "Cart in store …", as the desktop app names the document.
        public var title: String { String(localized: "Cart in store \(storeName)") }
    }

    /// One of the user's wanted lists (`BrickLink::WantedList`). Its lots are fetched separately.
    public struct WantedList: Identifiable, Hashable, Sendable {
        /// `wantedMoreID`; 0 is the default ("Main") list.
        public var id: Int
        public var name = ""
        public var description = ""
        /// Fraction of lots filled, 0...1.
        public var filled = 0.0
        public var lotCount = 0
        public var itemCount = 0
        public var itemLeftCount = 0

        public init(id: Int) { self.id = id }

        public var title: String { String(localized: "Wanted List \(name.isEmpty ? String(id) : name)") }
    }
}

// MARK: - Parsing

/// The JSON object assigned to `var <name> = {...};` in a BrickLink page.
func embeddedJSON(named name: String, in data: Data) throws -> [String: Any] {
    let bytes = [UInt8](data)
    guard let pos = bytes.firstRange(of: Array("var \(name)".utf8))?.lowerBound else {
        throw BrickLink.AccountError.invalidResponse("cannot find \(name) in the page")
    }
    guard let start = bytes[pos...].firstIndex(of: UInt8(ascii: "{")),
          let end = (bytes[start...].firstRange(of: Array("};\r\n".utf8)) ?? bytes[start...].firstRange(of: Array("};\n".utf8)))?.lowerBound
    else { throw BrickLink.AccountError.invalidResponse("found \(name), but could not parse it") }
    guard let json = try? JSONSerialization.jsonObject(with: Data(bytes[start ... end])) as? [String: Any] else {
        throw BrickLink.AccountError.invalidResponse("\(name) is not valid JSON")
    }
    return json
}

private extension [String: Any] {
    func string(_ key: String) -> String { self[key] as? String ?? (self[key] as? NSNumber)?.stringValue ?? "" }
    func int(_ key: String) -> Int { (self[key] as? NSNumber)?.intValue ?? Int(string(key)) ?? 0 }
    func double(_ key: String) -> Double { (self[key] as? NSNumber)?.doubleValue ?? Double(string(key)) ?? 0 }
}

/// `"US $1,234.50"` → 1234.5 (the amount starts at offset 4, like upstream; group separators dropped).
private func nativeAmount(_ s: String) -> Double {
    Double(s.dropFirst(4).replacing(",", with: "").trimmingCharacters(in: .whitespaces)) ?? 0
}

extension BrickLink.Cart {
    /// The carts in `globalcart.page` (`Carts::parseGlobalCart`), domestic first. Empty carts are skipped.
    static func parseGlobalCart(_ data: Data) throws -> [BrickLink.Cart] {
        let json = try embeddedJSON(named: "GlobalCartInfo", in: data)
        let stores = ["domestic", "international"].flatMap {
            (json[$0] as? [String: Any])?["stores"] as? [[String: Any]] ?? []
        }
        return stores.compactMap { store in
            let total = store.string("totalPriceNative")
            var cart = BrickLink.Cart(sellerID: store.int("sellerID"))
            cart.lotCount = store.int("totalLots")
            cart.itemCount = store.int("totalItems")
            guard cart.sellerID != 0, !total.isEmpty, cart.lotCount != 0, cart.itemCount != 0 else { return nil }
            // "US $12.00" is USD (BrickLink spells the others as "EUR 12.00").
            cart.currencyCode = total.dropFirst(2).hasPrefix(" $") ? String(total.prefix(2)) + "D" : String(total.prefix(3))
            cart.total = nativeAmount(total)
            cart.domestic = store.string("type") == "domestic"
            cart.lastUpdated = parseISODay(store.string("lastUpdated"))
            cart.sellerName = store.string("sellerName")
            cart.storeName = store.string("storeName")
            cart.countryCode = store.string("countryID")
            return cart
        }
    }

    /// A store cart from `getStoreCart.ajax` (`Carts::parseSellerCart`). Unlike upstream, lots with
    /// items or colors the catalog doesn't know are kept as `incomplete` (and counted in the report).
    static func parseStoreCart(_ data: Data, catalog: BrickLink.Catalog?) throws -> (lots: [BrickLink.Lot], report: BrickLink.ParseReport) {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw BrickLink.AccountError.invalidResponse("the cart is not valid JSON")
        }
        let items = (json["cart"] as? [String: Any])?["items"] as? [[String: Any]] ?? []
        var report = BrickLink.ParseReport()
        let lots = items.map { cartItem in
            var raw = BrickLink.RawReference()
            raw.itemID = cartItem.string("itemNo")
            let seq = cartItem.int("itemSeq")
            if seq != 0 { raw.itemID += "-\(seq)" }
            raw.itemTypeID = cartItem.string("itemType").first.map { Character($0.uppercased()) }
            raw.colorID = UInt32(clamping: cartItem.int("colorID"))
            var lot = BrickLink.Lot(reference: .unresolved(raw))
            lot.condition = cartItem.string("invNew") == "New" ? .new : .used
            lot.quantity = cartItem.int("cartQty")
            lot.price = nativeAmount(cartItem.string("nativePrice"))
            lot.comments = cartItem.string("invDescription").trimmingCharacters(in: .whitespacesAndNewlines)
            if let catalog {
                let resolution = catalog.resolution(of: raw)
                lot.reference = resolution.reference(keeping: raw)
                report.count(resolution.result)
            }
            if lot.itemType?.hasSubConditions ?? (lot.itemTypeID == "S") {
                switch cartItem.string("invComplete") {
                case "Complete": lot.subCondition = .complete
                case "Incomplete": lot.subCondition = .incomplete
                case "Sealed": lot.subCondition = .sealed
                default: break
                }
            }
            return lot
        }
        return (lots, report)
    }
}

extension BrickLink.WantedList {
    /// The lists in `wanted/list.page` (`WantedLists::parseGlobalWantedList`). Empty lists are skipped.
    static func parseWantedLists(_ data: Data) throws -> [BrickLink.WantedList] {
        let json = try embeddedJSON(named: "wlJson", in: data)
        let lists = json["wantedLists"] as? [[String: Any]] ?? []
        return lists.compactMap { entry in
            let id = entry["id"] == nil ? -1 : entry.int("id")
            var list = BrickLink.WantedList(id: id)
            list.name = entry.string("name")
            list.description = entry.string("desc")
            // Already a fraction (upstream divides by 100, so 87% showed as 0.87%).
            list.filled = min(max(entry.double("filledPct"), 0), 1)
            list.lotCount = entry.int("num")
            list.itemCount = entry.int("totalNum")
            // -1 when a list is over-filled.
            list.itemLeftCount = max(entry.int("totalLeft"), 0)
            guard id >= 0, !list.name.isEmpty, list.lotCount != 0, list.itemCount != 0 else { return nil }
            return list
        }
    }
}

private func parseISODay(_ s: String) -> BrickLink.Day? {
    let parts = s.split(separator: "-")
    guard parts.count == 3, let y = Int(parts[0]), let m = Int(parts[1]), let d = Int(parts[2].prefix(2)) else { return nil }
    return BrickLink.Day(year: y, month: m, day: d)
}
