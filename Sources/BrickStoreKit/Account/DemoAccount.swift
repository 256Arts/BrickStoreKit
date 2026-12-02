import Foundation

extension BrickLink.AccountClient {
    /// Signs in to a made-up account that never touches the network, for App Review and App Store
    /// screenshots. It answers BrickLink's requests with pages in BrickLink's own formats, so every
    /// download goes through the same parsers as a real account.
    public static let demoAccessToken = "demo"

    public nonisolated static func isDemo(accessToken: String?) -> Bool {
        accessToken?.trimmingCharacters(in: .whitespacesAndNewlines) == demoAccessToken
    }
}

extension BrickLink {
    /// The demo account's store, orders, carts and wanted lists. Dates count back from `today`, so
    /// the orders always look recent.
    enum DemoAccount {
        static let sessionToken = "demo-session"

        static func response(_ method: String, _ url: URL, form: [(String, String)], today: Date = .now) throws -> AccountClient.Response {
            let field = { (name: String) in form.first { $0.0 == name }?.1 ?? "" }
            let body: String
            switch url.path() {
            case "/invExcelFinal.asp": body = storeXML(today: today)
            case "/orderExcelFinal.asp":
                let kind = Order.Kind(rawValue: field("orderType")) ?? .received
                var matching = orders(today: today).filter { $0.kind == kind }
                if !field("orderID").isEmpty {
                    matching = matching.filter { $0.id == field("orderID") }
                } else if let y = Int(field("fYY")), let m = Int(field("fMM")), let d = Int(field("fDD")),
                          let ty = Int(field("tYY")), let tm = Int(field("tMM")), let td = Int(field("tDD")) {
                    let range = Day(year: y, month: m, day: d) ... Day(year: ty, month: tm, day: td)
                    matching = matching.filter { range.contains($0.day(today)) }
                }
                body = ordersXML(matching, today: today)
            case "/orderDetail.asp":
                guard let order = orders(today: today).first(where: { $0.id == field("ID") }) else { throw AccountError.http(404) }
                body = orderDetailHTML(order)
            case "/v2/globalcart.page": body = try globalCartHTML(today: today)
            case "/ajax/renovate/cart/getStoreCart.ajax":
                guard let cart = carts.first(where: { String($0.sellerID) == field("sid") }) else { throw AccountError.http(404) }
                body = try storeCartJSON(cart)
            case "/v2/wanted/list.page": body = try wantedListsHTML()
            case "/files/clone/wanted/downloadXML.file":
                guard let list = wantedLists.first(where: { String($0.id) == field("wantedMoreID") }) else { throw AccountError.http(404) }
                body = wantedListXML(list)
            default: throw AccountError.http(404)
            }
            return AccountClient.Response(status: 200, data: Data(body.utf8))
        }

        // MARK: Store

        private struct StoreLot {
            var type = "P", id: String, color: Int, quantity: Int, price: Double, condition = "N"
            var remarks = "", comments = "", tiers: [(Int, Double)] = [], sale = 0, cost = 0.0
            var stockroom = false, subCondition = "", addedDaysAgo = 90
        }

        private static let store: [StoreLot] = [
            StoreLot(id: "3001", color: 5, quantity: 120, price: 0.12, remarks: "A01", tiers: [(50, 0.11), (100, 0.10)], cost: 0.05, addedDaysAgo: 400),
            StoreLot(id: "3001", color: 1, quantity: 84, price: 0.11, remarks: "A01", cost: 0.05, addedDaysAgo: 400),
            StoreLot(id: "3004", color: 88, quantity: 350, price: 0.06, remarks: "A02", tiers: [(100, 0.05)], addedDaysAgo: 210),
            StoreLot(id: "3010", color: 2, quantity: 140, price: 0.09, remarks: "A03", addedDaysAgo: 180),
            StoreLot(id: "3622", color: 86, quantity: 96, price: 0.07, remarks: "A03", addedDaysAgo: 180),
            StoreLot(id: "2357", color: 59, quantity: 40, price: 0.15, remarks: "A04", addedDaysAgo: 75),
            StoreLot(id: "3040", color: 88, quantity: 72, price: 0.08, remarks: "A05", addedDaysAgo: 60),
            StoreLot(id: "3005", color: 4, quantity: 30, price: 0.06, remarks: "A06", sale: 10, addedDaysAgo: 30),
            StoreLot(id: "60593", color: 11, quantity: 24, price: 0.35, remarks: "B01", comments: "Includes glass", addedDaysAgo: 140),
            StoreLot(id: "60601", color: 12, quantity: 24, price: 0.18, remarks: "B01", addedDaysAgo: 140),
            StoreLot(id: "60592", color: 1, quantity: 18, price: 0.22, remarks: "B02", addedDaysAgo: 120),
            StoreLot(id: "60596", color: 1, quantity: 4, price: 0.45, remarks: "B02", addedDaysAgo: 120),
            StoreLot(id: "3069", color: 85, quantity: 200, price: 0.05, remarks: "C01", tiers: [(100, 0.04)], addedDaysAgo: 95),
            StoreLot(id: "3068", color: 1, quantity: 64, price: 0.10, condition: "U", remarks: "C01", addedDaysAgo: 95),
            StoreLot(id: "3070", color: 3, quantity: 150, price: 0.08, remarks: "C02", addedDaysAgo: 50),
            StoreLot(id: "87087", color: 86, quantity: 110, price: 0.05, remarks: "C02", addedDaysAgo: 50),
            StoreLot(id: "3062", color: 2, quantity: 60, price: 0.04, remarks: "C03", addedDaysAgo: 45),
            StoreLot(id: "4073", color: 5, quantity: 100, price: 0.03, remarks: "C03", addedDaysAgo: 45),
            StoreLot(id: "98138", color: 36, quantity: 48, price: 0.06, remarks: "C03", addedDaysAgo: 20),
            StoreLot(id: "3024", color: 85, quantity: 400, price: 0.02, remarks: "D01", tiers: [(200, 0.018)], addedDaysAgo: 300),
            StoreLot(id: "3023", color: 11, quantity: 300, price: 0.03, remarks: "D01", addedDaysAgo: 300),
            StoreLot(id: "15573", color: 2, quantity: 50, price: 0.04, remarks: "D02", addedDaysAgo: 15),
            StoreLot(id: "3020", color: 6, quantity: 30, price: 0.14, remarks: "D02", addedDaysAgo: 15),
            StoreLot(id: "3958", color: 86, quantity: 6, price: 0.85, condition: "U", remarks: "D03", comments: "Light play wear", addedDaysAgo: 8),
            StoreLot(type: "M", id: "hp007", color: 0, quantity: 1, price: 2.25, condition: "U", remarks: "M01", comments: "Cape has wrinkles", addedDaysAgo: 5),
            StoreLot(type: "M", id: "sw1178", color: 0, quantity: 3, price: 3.75, remarks: "M01", addedDaysAgo: 4),
            StoreLot(type: "S", id: "10297-1", color: 0, quantity: 1, price: 189.99, subCondition: "M", addedDaysAgo: 3),
            StoreLot(type: "S", id: "10270-1", color: 0, quantity: 1, price: 179.99, condition: "U", comments: "Complete with box",
                     stockroom: true, subCondition: "C", addedDaysAgo: 2),
        ]

        private static func storeXML(today: Date) -> String {
            let items = store.enumerated().map { index, lot in
                var xml = """
                   <ITEM>
                      <LOTID>\(470_000_001 + index)</LOTID>
                      <DATEADDED>\(us(Day(today).adding(days: -lot.addedDaysAgo)))</DATEADDED>
                      <COLOR>\(lot.color)</COLOR>
                      <PRICE>\(amount(lot.price, 3))</PRICE>
                      <QTY>\(lot.quantity)</QTY>
                      <BULK>1</BULK>
                      <DESCRIPTION>\(escape(lot.comments))</DESCRIPTION>
                      <CONDITION>\(lot.condition)</CONDITION>
                      <ITEMTYPE>\(lot.type)</ITEMTYPE>
                      <ITEMID>\(lot.id)</ITEMID>
                      <SALE>\(lot.sale)</SALE>
                      <REMARKS>\(escape(lot.remarks))</REMARKS>

                """
                if !lot.subCondition.isEmpty { xml += "      <SUBCONDITION>\(lot.subCondition)</SUBCONDITION>\n" }
                for (n, tier) in lot.tiers.enumerated() {
                    xml += "      <TQ\(n + 1)>\(tier.0)</TQ\(n + 1)><TP\(n + 1)>\(amount(tier.1, 3))</TP\(n + 1)>\n"
                }
                if lot.cost > 0 { xml += "      <MYCOST>\(amount(lot.cost, 3))</MYCOST>\n" }
                if lot.stockroom { xml += "      <STOCKROOM>Y</STOCKROOM>\n      <STOCKROOMID>A</STOCKROOMID>\n" }
                return xml + "      <BASECURRENCYCODE>USD</BASECURRENCYCODE>\n   </ITEM>\n"
            }
            return "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<INVENTORY>\n" + items.joined() + "</INVENTORY>\n"
        }

        // MARK: Orders

        private struct OrderItem {
            var type = "P", id: String, color: Int, quantity: Int, price: Double, condition = "N", remarks = ""
        }

        private struct DemoOrder {
            var id: String, kind: Order.Kind, daysAgo: Int, otherParty: String, location: String, status: String
            var shipping: Double, payment = "PayPal (Onsite)", payCurrency = "USD", tracking = "", remarks = ""
            var name: String, address: [String], phone: String
            var items: [OrderItem]

            func day(_ today: Date) -> Day { Day(today).adding(days: -daysAgo) }
            var total: Double { items.reduce(0) { $0 + Double($1.quantity) * $1.price } }
        }

        private static let me = (username: "demo_bricks", store: "Demo Bricks", name: "Alex Demo",
                                 address: ["100 Brick Lane", "Toronto", "ON M5V 2T6", "Canada"])

        private static func orders(today: Date) -> [DemoOrder] {
            [
                DemoOrder(id: "31800427", kind: .received, daysAgo: 0, otherParty: "brickfan_88", location: "USA, California", status: "Pending",
                          shipping: 6.50, name: "Sam Rivera", address: ["742 Evergreen Ave", "San Jose, CA 95112", "USA"], phone: "+1 408 555 0142",
                          items: [OrderItem(id: "3001", color: 5, quantity: 40, price: 0.11, remarks: "A01"),
                                  OrderItem(id: "3004", color: 88, quantity: 100, price: 0.05, remarks: "A02"),
                                  OrderItem(id: "60593", color: 11, quantity: 6, price: 0.35, remarks: "B01")]),
                DemoOrder(id: "31800391", kind: .received, daysAgo: 1, otherParty: "modular_mike", location: "Canada, Ontario", status: "Paid",
                          shipping: 4.25, payCurrency: "CAD", name: "Mike Chen", address: ["18 Queen St W", "Ottawa", "ON K1P 5H9", "Canada"],
                          phone: "+1 613 555 0187",
                          // The order to pick (App Store screenshots): lots across several bins.
                          items: [OrderItem(type: "S", id: "10312-1", color: 0, quantity: 1, price: 229.99),
                                  OrderItem(id: "3069", color: 85, quantity: 50, price: 0.05, remarks: "C01"),
                                  OrderItem(id: "3001", color: 1, quantity: 24, price: 0.11, remarks: "A01"),
                                  OrderItem(id: "3010", color: 2, quantity: 30, price: 0.09, remarks: "A03"),
                                  OrderItem(id: "60593", color: 11, quantity: 8, price: 0.35, remarks: "B01"),
                                  OrderItem(id: "60601", color: 12, quantity: 8, price: 0.18, remarks: "B01"),
                                  OrderItem(id: "3070", color: 3, quantity: 40, price: 0.08, remarks: "C02")]),
                DemoOrder(id: "31800212", kind: .received, daysAgo: 3, otherParty: "klemmbaustein_de", location: "Germany", status: "Packed",
                          shipping: 14.80, payCurrency: "EUR", remarks: "Please pack the plates in bags",
                          name: "Jonas Becker", address: ["Lindenstraße 12", "10969 Berlin", "Germany"], phone: "+49 30 5550 1234",
                          items: [OrderItem(id: "3024", color: 85, quantity: 200, price: 0.018, remarks: "D01"),
                                  OrderItem(id: "3023", color: 11, quantity: 120, price: 0.03, remarks: "D01"),
                                  OrderItem(id: "15573", color: 2, quantity: 20, price: 0.04, remarks: "D02"),
                                  OrderItem(id: "3020", color: 6, quantity: 10, price: 0.14, remarks: "D02")]),
                DemoOrder(id: "31799864", kind: .received, daysAgo: 6, otherParty: "lena_builds", location: "Netherlands", status: "Shipped",
                          shipping: 12.40, payCurrency: "EUR", tracking: "CA123456789CA",
                          name: "Lena de Vries", address: ["Keizersgracht 221", "1016 DV Amsterdam", "Netherlands"], phone: "+31 20 555 0199",
                          items: [OrderItem(type: "M", id: "sw1181", color: 0, quantity: 1, price: 3.62),
                                  OrderItem(id: "3958", color: 86, quantity: 2, price: 0.85, condition: "U", remarks: "D03")]),
                DemoOrder(id: "31799120", kind: .received, daysAgo: 12, otherParty: "aussie_bricks", location: "Australia, Victoria", status: "Received",
                          shipping: 18.90, payment: "Stripe", tracking: "CA987654321CA",
                          name: "Olivia Grant", address: ["5 Collins St", "Melbourne VIC 3000", "Australia"], phone: "+61 3 5550 1182",
                          items: [OrderItem(id: "3010", color: 2, quantity: 60, price: 0.09, remarks: "A03"),
                                  OrderItem(id: "3622", color: 86, quantity: 40, price: 0.07, remarks: "A03"),
                                  OrderItem(id: "2357", color: 59, quantity: 12, price: 0.15, remarks: "A04")]),
                DemoOrder(id: "31797455", kind: .received, daysAgo: 25, otherParty: "studs_up", location: "USA, Texas", status: "Completed",
                          shipping: 7.10, name: "Chris Walker", address: ["901 Congress Ave", "Austin, TX 78701", "USA"], phone: "+1 512 555 0163",
                          items: [OrderItem(id: "60601", color: 12, quantity: 24, price: 0.18, remarks: "B01"),
                                  OrderItem(id: "60592", color: 1, quantity: 12, price: 0.22, remarks: "B02"),
                                  OrderItem(id: "60596", color: 1, quantity: 2, price: 0.45, remarks: "B02")]),
                DemoOrder(id: "31795018", kind: .received, daysAgo: 41, otherParty: "atelier_brique", location: "France", status: "Completed",
                          shipping: 15.60, payCurrency: "EUR", name: "Camille Martin", address: ["8 Rue des Rosiers", "75004 Paris", "France"],
                          phone: "+33 1 55 50 12 34",
                          items: [OrderItem(type: "S", id: "10278-1", color: 0, quantity: 1, price: 199.99)]),
                DemoOrder(id: "21544310", kind: .placed, daysAgo: 8, otherParty: "Maple Bricks", location: "Canada, Quebec", status: "Shipped",
                          shipping: 5.00, payCurrency: "CAD", tracking: "CA555000111CA",
                          name: "Julie Tremblay", address: ["300 Rue Sainte-Catherine", "Montréal", "QC H2X 1L7", "Canada"], phone: "+1 514 555 0110",
                          items: [OrderItem(id: "3001", color: 1, quantity: 100, price: 0.09),
                                  OrderItem(id: "3005", color: 4, quantity: 50, price: 0.05)]),
                DemoOrder(id: "21539876", kind: .placed, daysAgo: 30, otherParty: "Brick Depot", location: "USA, Oregon", status: "Received",
                          shipping: 9.75, name: "Pat Morgan", address: ["44 Pearl St", "Portland, OR 97209", "USA"], phone: "+1 503 555 0171",
                          items: [OrderItem(id: "3068", color: 1, quantity: 64, price: 0.08, condition: "U"),
                                  OrderItem(id: "98138", color: 36, quantity: 48, price: 0.05)]),
            ]
        }

        private static func ordersXML(_ orders: [DemoOrder], today: Date) -> String {
            let body = orders.map { order in
                let party = order.kind == .received ? "BUYER" : "SELLER"
                let date = us(order.day(today))
                let items = order.items.enumerated().map { index, item in
                    """
                          <ITEM>
                             <ORDERITEMID>\(Int(order.id)! * 10 + index)</ORDERITEMID>
                             <ORDERBATCH>1</ORDERBATCH>
                             <COLOR>\(item.color)</COLOR>
                             <PRICE>\(amount(item.price, 3))</PRICE>
                             <QTY>\(item.quantity)</QTY>
                             <CONDITION>\(item.condition)</CONDITION>
                             <ITEMTYPE>\(item.type)</ITEMTYPE>
                             <ITEMID>\(item.id)</ITEMID>
                             <REMARKS>\(escape(item.remarks))</REMARKS>
                          </ITEM>

                    """
                }.joined()
                return """
                   <ORDER>
                      <ORDERID>\(order.id)</ORDERID>
                      <ORDERDATE>\(date)</ORDERDATE>
                      <ORDERSTATUSCHANGED>\(us(order.day(today).adding(days: min(order.daysAgo, 2))))</ORDERSTATUSCHANGED>
                      <\(party)>\(escape(order.otherParty))</\(party)>
                      <ORDERSHIPPING>\(amount(order.shipping, 2))</ORDERSHIPPING>
                      <ORDERTOTAL>\(amount(order.total, 2))</ORDERTOTAL>
                      <ORDERSALESTAX>0.00</ORDERSALESTAX>
                      <ORDERVAT>0.00</ORDERVAT>
                      <BASECURRENCYCODE>USD</BASECURRENCYCODE>
                      <BASEGRANDTOTAL>\(amount(order.total + order.shipping, 2))</BASEGRANDTOTAL>
                      <PAYCURRENCYCODE>\(order.payCurrency)</PAYCURRENCYCODE>
                      <ORDERLOTS>\(order.items.count)</ORDERLOTS>
                      <ORDERITEMS>\(order.items.reduce(0) { $0 + $1.quantity })</ORDERITEMS>
                      <ORDERSTATUS>\(order.status)</ORDERSTATUS>
                      <PAYMENTTYPE>\(escape(order.payment))</PAYMENTTYPE>
                      <PAYMENTSTATUS>\(order.status == "Pending" ? "None" : "Completed")</PAYMENTSTATUS>
                      <ORDERREMARKS>\(escape(order.remarks))</ORDERREMARKS>
                      <ORDERTRACKNO>\(order.tracking)</ORDERTRACKNO>
                      <LOCATION>\(escape(order.location))</LOCATION>

                """ + items + "   </ORDER>\n"
            }.joined()
            return "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<ORDERS>\n" + body + "</ORDERS>\n"
        }

        /// The buyer's table, then the seller's, like `orderDetail.asp`.
        private static func orderDetailHTML(_ order: DemoOrder) -> String {
            func table(_ name: String, _ address: [String], phone: String?) -> String {
                var html = #"<TABLE><TR><TD WIDTH="25%" VALIGN="TOP">&nbsp;Name & Address:</TD><TD WIDTH="75%">"#
                html += ([name] + address).joined(separator: "<BR>") + "</TD></TR>"
                if let phone { html += #"<TR><TD WIDTH="25%" VALIGN="TOP">&nbsp;Phone:</TD><TD WIDTH="75%">\#(phone)</TD></TR>"# }
                return html + "</TABLE>\n"
            }
            let mine = table(me.name, me.address, phone: nil)
            let theirs = table(order.name, order.address, phone: order.phone)
            let tables = order.kind == .received ? theirs + mine : table(me.name, me.address, phone: "+1 416 555 0100") + theirs
            return "<HTML><BODY>\n" + tables + "</BODY></HTML>\n"
        }

        // MARK: Carts

        private struct DemoCart {
            var sellerID: Int, sellerName: String, storeName: String, domestic: Bool, country: String, currency: String
            var updatedDaysAgo: Int
            var items: [OrderItem]
            var total: Double { items.reduce(0) { $0 + Double($1.quantity) * $1.price } }
        }

        private static let carts: [DemoCart] = [
            DemoCart(sellerID: 81_201, sellerName: "maple_bricks", storeName: "Maple Bricks", domestic: true, country: "CA", currency: "CA $",
                     updatedDaysAgo: 1,
                     items: [OrderItem(id: "3001", color: 11, quantity: 40, price: 0.14),
                             OrderItem(id: "3003", color: 3, quantity: 60, price: 0.10),
                             OrderItem(id: "3039", color: 5, quantity: 24, price: 0.12),
                             OrderItem(type: "S", id: "10255-1", color: 0, quantity: 1, price: 329.00, condition: "U")]),
            DemoCart(sellerID: 64_088, sellerName: "brick_depot", storeName: "Brick Depot", domestic: false, country: "US", currency: "US $",
                     updatedDaysAgo: 4,
                     items: [OrderItem(id: "3710", color: 85, quantity: 150, price: 0.03),
                             OrderItem(id: "3022", color: 1, quantity: 80, price: 0.04)]),
        ]

        private static func price(_ value: Double, _ currency: String) -> String {
            currency + value.formatted(.number.precision(.fractionLength(2)).locale(Locale(identifier: "en_US")))
        }

        private static func globalCartHTML(today: Date) throws -> String {
            func stores(domestic: Bool) -> [[String: Any]] {
                carts.filter { $0.domestic == domestic }.map { cart in
                    ["sellerID": cart.sellerID, "sellerName": cart.sellerName, "storeName": cart.storeName,
                     "type": domestic ? "domestic" : "international", "totalLots": cart.items.count,
                     "totalItems": cart.items.reduce(0) { $0 + $1.quantity }, "totalPriceNative": price(cart.total, cart.currency),
                     "lastUpdated": Day(today).adding(days: -cart.updatedDaysAgo).description, "countryID": cart.country]
                }
            }
            let info: [String: Any] = ["domestic": ["stores": stores(domestic: true)], "international": ["stores": stores(domestic: false)]]
            return "<html><script type=\"text/javascript\">\nvar GlobalCartInfo = \(try json(info));\n</script></html>\n"
        }

        private static func storeCartJSON(_ cart: DemoCart) throws -> String {
            let items: [[String: Any]] = cart.items.map { item in
                let (number, seq) = item.type == "S" ? (String(item.id.split(separator: "-")[0]), Int(item.id.split(separator: "-")[1]) ?? 1) : (item.id, 0)
                return ["itemNo": number, "itemSeq": seq, "itemType": item.type, "colorID": item.color,
                        "invNew": item.condition == "N" ? "New" : "Used", "invComplete": item.type == "S" ? "Complete" : "",
                        "cartQty": item.quantity, "nativePrice": price(item.price, cart.currency), "invDescription": ""]
            }
            return try json(["returnCode": 0, "cart": ["items": items]])
        }

        // MARK: Wanted lists

        private struct WantedItem {
            var id: String, color: Int, quantity: Int, filled = 0, maxPrice = -1.0, condition = "X", remarks = ""
        }

        private struct DemoWantedList {
            var id: Int, name: String, description = ""
            var items: [WantedItem]
        }

        private static let wantedLists: [DemoWantedList] = [
            DemoWantedList(id: 0, name: "Default Wanted List", items: [
                WantedItem(id: "3024", color: 86, quantity: 200, filled: 120),
                WantedItem(id: "3069", color: 11, quantity: 50),
                WantedItem(id: "3062", color: 2, quantity: 40, filled: 40),
            ]),
            DemoWantedList(id: 52_101, name: "Corner Café Restoration", description: "Missing parts for a used set", items: [
                WantedItem(id: "60593", color: 11, quantity: 8, filled: 6, maxPrice: 0.40, condition: "N"),
                WantedItem(id: "60601", color: 12, quantity: 8, maxPrice: 0.25),
                WantedItem(id: "3622", color: 86, quantity: 16, filled: 16),
                WantedItem(id: "87087", color: 86, quantity: 24, filled: 10, remarks: "Bay window"),
            ]),
            DemoWantedList(id: 52_188, name: "Castle MOC", items: [
                WantedItem(id: "3004", color: 86, quantity: 400, filled: 150, maxPrice: 0.06),
                WantedItem(id: "3010", color: 86, quantity: 120),
                WantedItem(id: "2357", color: 86, quantity: 36, filled: 12),
                WantedItem(id: "3040", color: 88, quantity: 60, condition: "U"),
            ]),
        ]

        private static func wantedListsHTML() throws -> String {
            let lists: [[String: Any]] = wantedLists.map { list in
                let total = list.items.reduce(0) { $0 + $1.quantity }
                let left = list.items.reduce(0) { $0 + max($1.quantity - $1.filled, 0) }
                return ["id": list.id, "name": list.name, "desc": list.description, "filledPct": Double(total - left) / Double(total),
                        "items": [], "num": list.items.count, "totalNum": total, "totalLeft": left]
            }
            return "<html><script type=\"text/javascript\">\nvar wlJson = \(try json(["wantedLists": lists]));\n</script></html>\n"
        }

        private static func wantedListXML(_ list: DemoWantedList) -> String {
            let items = list.items.map { item in
                """
                <ITEM>
                <ITEMTYPE>P</ITEMTYPE>
                <ITEMID>\(item.id)</ITEMID>
                <COLOR>\(item.color)</COLOR>
                <MAXPRICE>\(amount(item.maxPrice, 4))</MAXPRICE>
                <MINQTY>\(item.quantity)</MINQTY>
                <QTYFILLED>\(item.filled)</QTYFILLED>
                <CONDITION>\(item.condition)</CONDITION>
                <REMARKS>\(escape(item.remarks))</REMARKS>
                <NOTIFY>N</NOTIFY>
                </ITEM>

                """
            }.joined()
            return "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<INVENTORY>\n" + items + "</INVENTORY>\n"
        }

        // MARK: Formatting

        private static func us(_ day: Day) -> String { "\(day.month)/\(day.day)/\(day.year)" }
        private static func amount(_ value: Double, _ digits: Int) -> String { String(format: "%.\(digits)f", value) }
        private static func escape(_ s: String) -> String {
            s.replacing("&", with: "&amp;").replacing("<", with: "&lt;").replacing(">", with: "&gt;")
        }
        private static func json(_ object: Any) throws -> String {
            String(decoding: try JSONSerialization.data(withJSONObject: object, options: .sortedKeys), as: UTF8.self)
        }
    }
}
