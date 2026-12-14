import Foundation

extension BrickLink.Day {
    /// `M/d/yyyy` (BrickLink's US format); `nil` if it doesn't parse.
    init?(us string: String) {
        let parts = string.trimmingCharacters(in: .whitespaces).split(separator: "/")
        guard parts.count == 3, let m = Int(parts[0]), let d = Int(parts[1]), let y = Int(parts[2]),
              (1 ... 12).contains(m), (1 ... 31).contains(d), y > 0 else { return nil }
        self.init(year: y, month: m, day: d)
    }
}

extension BrickLink.Order {
    /// The order's lots from the XML kept in `payload` (one `ORDER` element with its `ITEM`s), with `orderID` set.
    func inventory(catalog: BrickLink.Catalog?) throws -> (inventory: BrickLink.Inventory, report: BrickLink.ParseReport) {
        let result = try BrickLink.importXML(payload, source: .order, catalog: catalog)
        var inventory = result.inventory
        if !currencyCode.isEmpty { inventory.currencyCode = currencyCode }
        inventory.orderID = id
        return (inventory, result.report)
    }
}

// MARK: - Parsing

extension BrickLink.Order {
    /// Parses an `orderExcelFinal.asp` download (`Orders::parseOrdersXML`).
    static func parseOrders(_ data: Data, catalog: BrickLink.Catalog?) throws -> [BrickLink.Order] {
        var data = data
        if catalog?.xmlWorkarounds.contains(.unescapedOrderText) ?? true {
            data = escapeStrayAmpersands(data)
        }
        let root = try XMLReader.parse(data)
        let orders = root.name == "ORDER" ? [root] : root.elements.filter { $0.name == "ORDER" }
        return try orders.map { element in
            var order = BrickLink.Order(id: "", kind: .received, date: .init(year: 0, month: 0, day: 0))
            var date: BrickLink.Day?
            for field in element.elements {
                let v = field.text
                switch field.name {
                case "ORDERID": order.id = v
                case "BUYER": order.otherParty = v; order.kind = .received
                case "SELLER": order.otherParty = v; order.kind = .placed
                case "ORDERDATE": date = .init(us: v)
                case "ORDERSTATUSCHANGED": order.lastUpdated = .init(us: v)
                case "ORDERSHIPPING": order.shipping = v.double
                case "ORDERINSURANCE": order.insurance = v.double
                case "ORDERADDCHRG1": order.additionalCharge1 = v.double
                case "ORDERADDCHRG2": order.additionalCharge2 = v.double
                case "ORDERCREDIT": order.credit = v.double
                case "ORDERCREDITCOUPON": order.coupon = v.double
                case "ORDERTOTAL": order.subtotal = v.double
                case "ORDERSALESTAX": order.salesTax = v.double
                case "ORDERVAT": order.vatCollectedByBrickLink = v.double
                case "BASECURRENCYCODE": order.currencyCode = v
                case "BASEGRANDTOTAL": order.grandTotal = v.double
                case "PAYCURRENCYCODE": order.paymentCurrencyCode = v
                case "ORDERLOTS": order.lotCount = v.int
                case "ORDERITEMS": order.itemCount = v.int
                case "ORDERCOST": order.finalTotal = v.double
                case "ORDERSTATUS": order.status = .init(brickLink: v)
                case "PAYMENTTYPE": order.paymentMethod = v
                case "ORDERREMARKS": order.remarks = v
                case "ORDERTRACKNO": order.trackingNumbers = v
                case "PAYMENTSTATUS": order.paymentStatus = v
                case "PAYMENTSTATUSCHANGED": order.paymentDate = .init(us: v)
                case "VATCHARGES": order.vatChargedBySeller = v.double
                case "LOCATION":
                    let country = v.components(separatedBy: ", ").first ?? ""
                    order.countryCode = BrickLink.countryCode(forBrickLinkName: country) ?? ""
                default: break
                }
            }
            guard !order.id.isEmpty, let date else { throw BrickLink.AccountError.invalidResponse("order without ID and DATE") }
            order.date = date
            var writer = XMLWriter()
            writer.startDocument()
            writer.write(element)
            order.payload = Data(writer.output.utf8)
            return order
        }
    }

    /// BrickLink leaves `&` unescaped in a few fields: escape every `&` not followed by `;` within six
    /// characters (stopping at `<`, `>` or `&`).
    static func escapeStrayAmpersands(_ data: Data) -> Data {
        let bytes = [UInt8](data)
        var out = [UInt8]()
        out.reserveCapacity(bytes.count)
        for (pos, b) in bytes.enumerated() {
            out.append(b)
            guard b == UInt8(ascii: "&") else { continue }
            var replace = true
            for c in bytes[(pos + 1) ..< min(pos + 7, bytes.count)] {
                if c == UInt8(ascii: ";") { replace = false; break }
                if c == UInt8(ascii: "<") || c == UInt8(ascii: ">") || c == UInt8(ascii: "&") { break }
            }
            if replace { out.append(contentsOf: Array("amp;".utf8)) }
        }
        return Data(out)
    }

    /// Name/address and phone from an `orderDetail.asp` page (`Orders::parseAddressAndPhone`). Placed
    /// orders list our own address first.
    static func parseAddressAndPhone(kind: Kind, html data: Data) -> (address: String, phone: String)? {
        let s = String(decoding: data, as: UTF8.self)
        let addressRegex = #/<TD WIDTH="25%" VALIGN="TOP">&nbsp;Name & Address:</TD>\s*<TD WIDTH="75%">(.*?)</TD>/#
        var matches = s.matches(of: addressRegex)[...]
        if kind == .placed { matches = matches.dropFirst() }
        guard let match = matches.first else { return nil }
        let address = String(match.output.1).replacing(#/<[bB][rR] ?/?>/#, with: "\n")
        let phoneRegex = #/<TD WIDTH="25%" VALIGN="TOP">&nbsp;Phone:</TD>\s*<TD WIDTH="75%">(.*?)</TD>/#
        let phone = s[match.range.upperBound...].firstMatch(of: phoneRegex).map { String($0.output.1) } ?? ""
        return (address, phone)
    }
}
