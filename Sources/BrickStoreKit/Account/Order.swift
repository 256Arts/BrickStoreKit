import Foundation

extension BrickLink {
    /// A calendar day as BrickLink reports it (no time, no time zone).
    public struct Day: Hashable, Comparable, Codable, Sendable, CustomStringConvertible {
        public var year: Int
        public var month: Int
        public var day: Int

        public init(year: Int, month: Int, day: Int) {
            self.year = year
            self.month = month
            self.day = day
        }

        /// The day `date` falls on in `timeZone`.
        public init(_ date: Date, in timeZone: TimeZone = .current) {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone
            let c = calendar.dateComponents([.year, .month, .day], from: date)
            self.init(year: c.year ?? 1970, month: c.month ?? 1, day: c.day ?? 1)
        }

        /// `M/d/yyyy` (BrickLink's US format); `nil` if it doesn't parse.
        init?(us string: String) {
            let parts = string.trimmingCharacters(in: .whitespaces).split(separator: "/")
            guard parts.count == 3, let m = Int(parts[0]), let d = Int(parts[1]), let y = Int(parts[2]),
                  (1 ... 12).contains(m), (1 ... 31).contains(d), y > 0 else { return nil }
            self.init(year: y, month: m, day: d)
        }

        /// Midnight at the start of this day in `timeZone`.
        public func date(in timeZone: TimeZone = .current) -> Date {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone
            return calendar.date(from: DateComponents(year: year, month: month, day: day)) ?? .distantPast
        }

        public func adding(days: Int) -> Day {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = .gmt
            return Day(calendar.date(byAdding: .day, value: days, to: date(in: .gmt))!, in: .gmt)
        }

        public static func < (a: Day, b: Day) -> Bool { (a.year, a.month, a.day) < (b.year, b.month, b.day) }
        public var description: String { String(format: "%04d-%02d-%02d", year, month, day) }
    }

    /// A BrickLink order, received (we sell) or placed (we buy) (`BrickLink::Order`).
    public struct Order: Identifiable, Hashable, Codable, Sendable {
        public enum Kind: String, Hashable, Codable, Sendable, CaseIterable {
            case received, placed
        }

        public enum Status: String, Hashable, Codable, Sendable, CaseIterable {
            case unknown = "Unknown", pending = "Pending", updated = "Updated", processing = "Processing"
            case ready = "Ready", paid = "Paid", packed = "Packed", shipped = "Shipped", received = "Received"
            case completed = "Completed", ocr = "OCR", npb = "NPB", npx = "NPX", nrs = "NRS", nss = "NSS"
            case cancelled = "Cancelled"

            /// BrickLink's own spelling (`Order::statusFromString`); anything else is `unknown`.
            public init(brickLink: String) { self = Status(rawValue: brickLink) ?? .unknown }

            public var localizedName: String {
                switch self {
                case .unknown: String(localized: "Unknown")
                case .pending: String(localized: "Pending")
                case .updated: String(localized: "Updated")
                case .processing: String(localized: "Processing")
                case .ready: String(localized: "Ready")
                case .paid: String(localized: "Paid")
                case .packed: String(localized: "Packed")
                case .shipped: String(localized: "Shipped")
                case .received: String(localized: "Received")
                case .completed: String(localized: "Completed")
                case .ocr: String(localized: "Order Cancel Request (OCR)")
                case .npb: String(localized: "Non-Paying Buyer (NPB)")
                case .npx: String(localized: "Non-Paying Buyer Cancelled (NPX)")
                case .nrs: String(localized: "Non-Responding Seller (NRS)")
                case .nss: String(localized: "Non-Shipping Seller (NSS)")
                case .cancelled: String(localized: "Cancelled")
                }
            }
        }

        public var id: String
        public var kind: Kind
        public var date: Day
        public var lastUpdated: Day?
        /// The buyer of a received order, the seller of a placed one.
        public var otherParty = ""
        public var status = Status.unknown

        public var shipping = 0.0
        public var insurance = 0.0
        public var additionalCharges1 = 0.0
        public var additionalCharges2 = 0.0
        public var credit = 0.0
        public var creditCoupon = 0.0
        public var orderTotal = 0.0
        /// US sales tax collected by BrickLink.
        public var usSalesTax = 0.0
        public var grandTotal = 0.0
        /// VAT charged by the seller.
        public var vatChargeSeller = 0.0
        /// VAT collected by BrickLink.
        public var vatChargeBrickLink = 0.0
        public var currencyCode = ""
        public var paymentCurrencyCode = ""
        public var lotCount = 0
        public var itemCount = 0
        public var cost = 0.0

        public var paymentType = ""
        public var paymentStatus = ""
        public var paymentLastUpdated: Day?
        public var remarks = ""
        public var trackingNumber = ""
        /// ISO code of the other party's country.
        public var countryCode = ""
        /// Name and address lines, fetched separately from the order page (`nil` = not fetched yet).
        public var address: String?
        public var phone: String?

        /// The order's own XML (one `ORDER` element with its `ITEM`s), kept to build the lots on demand.
        var xml = Data()

        public init(id: String, kind: Kind, date: Day) {
            self.id = id
            self.kind = kind
            self.date = date
        }

        /// The order's lots as a new inventory (`DocumentIO::importBrickLinkOrder`), with `orderID` set.
        public func inventory(database: Database?) throws -> (inventory: Inventory, report: ParseReport) {
            let result = try BrickLink.importXML(xml, source: .order, database: database)
            var inventory = result.inventory
            if !currencyCode.isEmpty { inventory.currencyCode = currencyCode }
            inventory.orderID = id
            return (inventory, result.report)
        }

        /// A document title like the desktop app's: "Order 1234 (buyer)".
        public var title: String { String(localized: "Order #\(id) (\(otherParty))") }
    }
}

// MARK: - Parsing

extension BrickLink.Order {
    /// Parses an `orderExcelFinal.asp` download (`Orders::parseOrdersXML`).
    static func parseOrders(_ data: Data, database: BrickLink.Database?) throws -> [BrickLink.Order] {
        var data = data
        if database?.apiQuirks.contains(.orderXMLHasUnescapedFields) ?? true {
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
                case "ORDERADDCHRG1": order.additionalCharges1 = v.double
                case "ORDERADDCHRG2": order.additionalCharges2 = v.double
                case "ORDERCREDIT": order.credit = v.double
                case "ORDERCREDITCOUPON": order.creditCoupon = v.double
                case "ORDERTOTAL": order.orderTotal = v.double
                case "ORDERSALESTAX": order.usSalesTax = v.double
                case "ORDERVAT": order.vatChargeBrickLink = v.double
                case "BASECURRENCYCODE": order.currencyCode = v
                case "BASEGRANDTOTAL": order.grandTotal = v.double
                case "PAYCURRENCYCODE": order.paymentCurrencyCode = v
                case "ORDERLOTS": order.lotCount = v.int
                case "ORDERITEMS": order.itemCount = v.int
                case "ORDERCOST": order.cost = v.double
                case "ORDERSTATUS": order.status = .init(brickLink: v)
                case "PAYMENTTYPE": order.paymentType = v
                case "ORDERREMARKS": order.remarks = v
                case "ORDERTRACKNO": order.trackingNumber = v
                case "PAYMENTSTATUS": order.paymentStatus = v
                case "PAYMENTSTATUSCHANGED": order.paymentLastUpdated = .init(us: v)
                case "VATCHARGES": order.vatChargeSeller = v.double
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
            order.xml = Data(writer.output.utf8)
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
