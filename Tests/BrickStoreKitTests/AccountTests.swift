import Foundation
import Synchronization
import Testing
@testable import BrickCore
@testable import BrickInventoryTools
@testable import BrickStoreKit

func accountFixture(_ name: String) throws -> Data { try fixture("Account/" + name) }

let validToken = String(repeating: "aB3-_", count: 34) + "x"

// MARK: - Parsing (no network)

@Suite struct AccountParsingTests {
    /// Received and placed fixture orders, newest first.
    static let allOrderIDs = ["31000003", "21000001", "31000002", "20999999", "31000001"]

    @Test func tokenFormat() {
        #expect(validToken.count == 171)
        #expect(BrickLink.AccountClient.isWellFormed(accessToken: validToken))
        #expect(!BrickLink.AccountClient.isWellFormed(accessToken: String(validToken.dropLast())))
        #expect(!BrickLink.AccountClient.isWellFormed(accessToken: String(validToken.dropLast()) + "="))
        #expect(!BrickLink.AccountClient.isWellFormed(accessToken: ""))
    }

    @Test func formEncoding() {
        let s = BrickLink.AccountClient.formEncode([("a", ""), ("q", "x y&z+ü"), ("id", "1-2_3.4~")])
        #expect(s == "a=&q=x%20y%26z%2B%C3%BC&id=1-2_3.4~")
    }

    @Test func days() throws {
        let d = try #require(BrickLink.Day(us: "11/2/2026"))
        #expect(d == BrickLink.Day(year: 2026, month: 11, day: 2))
        #expect(BrickLink.Day(us: "13/2/2026") == nil)
        #expect(BrickLink.Day(us: "garbage") == nil)
        #expect(d.adding(days: -60) == BrickLink.Day(year: 2026, month: 9, day: 3))
        #expect(d.adding(days: 30) == BrickLink.Day(year: 2026, month: 12, day: 2))
        #expect(d < BrickLink.Day(year: 2026, month: 11, day: 3))
        #expect(BrickLink.Day(d.date(in: .gmt), in: .gmt) == d)
        #expect(d.description == "2026-11-02")
    }

    @Test func countries() {
        #expect(BrickLink.countryCode(forBrickLinkName: "Germany") == "DE")
        #expect(BrickLink.countryCode(forBrickLinkName: "USA") == "US")
        #expect(BrickLink.countryCode(forBrickLinkName: "Cote D'Ivoire") == "CI")
        #expect(BrickLink.countryCode(forBrickLinkName: "Atlantis") == nil)
        #expect(BrickLink.countryCode(forBrickLinkName: "") == nil)
    }

    @Test func storeInventory() throws {
        let result = try BrickLink.importXML(accountFixture("store.xml"), source: .store, catalog: nil)
        #expect(result.currencyCode == "USD")
        #expect(result.lots.count == 5)
        // Recorded lots: date-only DATEADDED (midnight in New York), empty or Eastern-time DATELASTSOLD, missing REMARKS.
        let recorded = result.lots[0]
        #expect(recorded.lotID == 400_000_001)
        #expect(recorded.itemID == "2335")
        #expect(recorded.colorID == 69)
        #expect(recorded.sale == 20)
        #expect(recorded.remarks == "1.1")
        #expect(recorded.dateAdded == Date(timeIntervalSince1970: 1_606_626_000)) // 2020-11-29 00:00 EST
        #expect(recorded.dateLastSold == nil)
        #expect(result.lots[1].condition == .used)
        #expect(result.lots[1].dateLastSold == Date(timeIntervalSince1970: 1_621_181_940)) // 12:19 PM EDT
        #expect(result.lots[2].remarks.isEmpty)

        let brick = result.lots[3]
        #expect(brick.lotID == 401_234_567)
        #expect(brick.itemID == "3001")
        #expect(brick.quantity == 120)
        #expect(brick.comments == "Bin 4 <top>")
        #expect(brick.bulkQuantity == 10)
        #expect(brick.tierPrices[1] == .init(quantity: 100, price: 0.13))
        // 3:04:05 PM EST
        #expect(brick.dateAdded == Date(timeIntervalSince1970: 1_793_649_845))
        #expect(brick.dateLastSold != nil)
        let set = result.lots[4]
        #expect(set.stockroom == .b)
        #expect(set.subCondition == .complete)
        #expect(set.retain)
        #expect(set.condition == .used)
    }

    @Test func strayAmpersands() {
        let fixed = BrickLink.Order.escapeStrayAmpersands(Data("R&D &amp; &#38; a&b<x>&".utf8))
        #expect(String(decoding: fixed, as: UTF8.self) == "R&amp;D &amp; &#38; a&amp;b<x>&amp;")
    }

    @Test func orders() throws {
        let orders = try BrickLink.Order.parseOrders(accountFixture("orders-received.xml"), catalog: nil)
        #expect(orders.map(\.id) == ["31000003", "31000002", "31000001", "21000001"])

        let recorded = orders[0]
        #expect(recorded.kind == .received)
        #expect(recorded.otherParty == "buyer_one")
        #expect(recorded.date == BrickLink.Day(year: 2026, month: 11, day: 29))
        #expect(recorded.status == .pending)
        #expect(recorded.countryCode == "CA")
        #expect(recorded.currencyCode == "USD")
        #expect(recorded.paymentCurrencyCode == "CAD")
        #expect(recorded.paymentMethod == "PayPal (Onsite)")
        #expect(recorded.grandTotal == 7.16)
        #expect(recorded.shipping == 0)
        #expect(recorded.lotCount == 2)
        #expect(orders[1].status == .completed)
        #expect(orders[1].shipping == 2.79)
        #expect(orders[1].lastUpdated == BrickLink.Day(year: 2026, month: 11, day: 26))
        let (recordedInventory, recordedReport) = try recorded.inventory(catalog: nil)
        #expect(recordedReport == BrickLink.ParseReport())
        #expect(recordedInventory.currencyCode == "USD")
        #expect(recordedInventory.lots.map(\.itemID) == ["sw1178", "sw1181"])
        #expect(recordedInventory.lots[0].itemTypeID == "M")
        #expect(recordedInventory.lots[0].lotID == 400_000_101)
        #expect(recordedInventory.lots[0].price == 3.534)
        #expect(recordedInventory.lots[0].remarks == "14.4")
        #expect(recordedInventory.lots[0].markerText == "1")

        let o = orders[3]
        #expect(o.kind == .received)
        #expect(o.otherParty == "brick_fan")
        #expect(o.date == BrickLink.Day(year: 2026, month: 11, day: 20))
        #expect(o.lastUpdated == BrickLink.Day(year: 2026, month: 11, day: 22))
        #expect(o.paymentDate == BrickLink.Day(year: 2026, month: 11, day: 21))
        #expect(o.status == .shipped)
        #expect(o.remarks == "Please pack R&D parts separately")
        #expect(o.countryCode == "DE")
        #expect(o.currencyCode == "CAD")
        #expect(o.paymentCurrencyCode == "EUR")
        #expect(o.grandTotal == 278.9)
        #expect(o.shipping == 12.5)
        #expect(o.vatCollectedByBrickLink == 3.1)
        #expect(o.lotCount == 2)
        #expect(o.itemCount == 1753)
        #expect(o.finalTotal == 87.6)
        #expect(o.address == nil)

        let (inventory, report) = try o.inventory(catalog: nil)
        #expect(report == BrickLink.ParseReport())
        #expect(inventory.orderID == "21000001")
        #expect(inventory.currencyCode == "CAD")
        #expect(inventory.lots.count == 2)
        #expect(inventory.lots[0].quantity == 1752)
        #expect(inventory.lots[0].markerText == "1")
        #expect(inventory.lots[1].comments == "Fish & chips")
        #expect(inventory.lots[1].itemTypeID == "M")

        let placed = try BrickLink.Order.parseOrders(accountFixture("orders-placed.xml"), catalog: nil)
        #expect(placed.count == 1)
        #expect(placed[0].kind == .placed)
        #expect(placed[0].otherParty == "Brick Shop")
        #expect(placed[0].lastUpdated == nil)
        #expect(placed[0].countryCode == "US")
    }

    @Test func orderWithoutDateIsRejected() {
        let xml = Data("<ORDERS><ORDER><ORDERID>1</ORDERID></ORDER></ORDERS>".utf8)
        #expect(throws: BrickLink.AccountError.self) { try BrickLink.Order.parseOrders(xml, catalog: nil) }
    }

    @Test func ordersSurviveCoding() throws {
        let orders = try BrickLink.Order.parseOrders(accountFixture("orders-received.xml"), catalog: nil)
        let decoded = try PropertyListDecoder().decode([BrickLink.Order].self, from: PropertyListEncoder().encode(orders))
        #expect(decoded == orders)
        #expect(try decoded[3].inventory(catalog: nil).inventory.lots.count == 2)
    }

    @Test func addressAndPhone() throws {
        let html = try accountFixture("order-detail.html")
        let received = try #require(BrickLink.Order.parseAddressAndPhone(kind: .received, html: html))
        #expect(received.address == "Jane Doe\n1 Main St\nSpringfield\nAB T0A 0A0\nCanada")
        #expect(received.phone == "+1 780 555 0100")
        // The seller block has no phone row.
        let placed = try #require(BrickLink.Order.parseAddressAndPhone(kind: .placed, html: html))
        #expect(placed.address == "John Roe\n2 Side Rd\nTownsville\nON A1A 1A1\nCanada")
        #expect(placed.phone == "")
        #expect(BrickLink.Order.parseAddressAndPhone(kind: .received, html: Data("<html/>".utf8)) == nil)
    }

    @Test func globalCart() throws {
        let carts = try BrickLink.Cart.parseGlobalCart(accountFixture("globalcart.html"))
        #expect(carts.map(\.sellerID) == [111, 222, 333])
        #expect(carts.map(\.currencyCode) == ["CAD", "USD", "EUR"])
        #expect(carts.map(\.total) == [12.34, 2000.11, 3.5])
        #expect(carts.map(\.isDomestic) == [true, false, false])
        #expect(carts[0].lastUpdated == BrickLink.Day(year: 2026, month: 11, day: 27))
        #expect(carts[0].storeName == "Maple Bricks")
        #expect(carts[0].sellerName == "maple_bricks")
        #expect(carts[0].countryCode == "CA")
        #expect(carts[0].lotCount == 3)
        #expect(carts[0].itemCount == 11)
    }

    @Test func embeddedJSONAcceptsUnixLineEnds() throws {
        let json = try embeddedJSON(named: "wlJson", in: Data("<script>\nvar wlJson = {\"a\":{\"b\":1}};\n</script>".utf8))
        #expect((json["a"] as? [String: Any])?["b"] as? Int == 1)
        #expect(throws: BrickLink.AccountError.self) { try embeddedJSON(named: "wlJson", in: Data("<html>login</html>".utf8)) }
    }

    @Test func storeCart() throws {
        let (lots, report) = try BrickLink.Cart.parseStoreCart(accountFixture("storecart.json"), catalog: nil)
        #expect(report == BrickLink.ParseReport())
        #expect(lots.count == 3)
        #expect(lots[0].itemID == "3001")
        #expect(lots[0].colorID == 5)
        #expect(lots[0].quantity == 10)
        #expect(lots[0].price == 0.12)
        #expect(lots[0].comments == "Bin 4")
        #expect(lots[0].condition == .new)
        #expect(lots[1].itemID == "10179-1")
        #expect(lots[1].itemTypeID == "S")
        #expect(lots[1].price == 1999.99)
        #expect(lots[1].condition == .used)
        #expect(lots[1].subCondition == .complete)
        #expect(lots[2].colorID == 11)
        #expect(lots.allSatisfy { $0.isIncomplete })
    }

    @Test func wantedLists() throws {
        let lists = try BrickLink.WantedList.parseWantedLists(accountFixture("wantedlists.html"))
        #expect(lists.map(\.id) == [1001, 0, 1002, 1003])
        #expect(lists[0].name == "Kaadu x2")
        #expect(abs(lists[0].filled - 0.871) < 0.001)
        #expect(lists[0].lotCount == 31)
        #expect(lists[0].itemCount == 124)
        #expect(lists[0].itemLeftCount == 12)
        #expect(lists[0].title == "Wanted List Kaadu x2")
        #expect(lists[1].description == "")
        #expect(lists[2].filled == 0)
        #expect(lists[3].itemLeftCount == 0)

        // MAXPRICE -1 is "no maximum"; CONDITION X is "any" (not used), and uploads omit it.
        let wanted = try BrickLink.importXML(accountFixture("wantedlist.xml"), source: .wanted, catalog: nil)
        #expect(wanted.lots.map(\.quantity) == [2, 2, 2, 20])
        #expect(wanted.lots.map(\.price) == [0, 0, 0, 0.1])
        #expect(wanted.lots.map(\.condition) == [.any, .any, .any, .new])
        #expect(wanted.lots[3].remarks == "for <castle>")
    }

    @Test func webPages() {
        #expect(BrickLink.WebPage.order("21000001").absoluteString == "https://www.bricklink.com/orderDetail.asp?ID=21000001")
        #expect(BrickLink.WebPage.storeLot(5).absoluteString == "https://www.bricklink.com/inventory_detail.asp?invID=5")
        #expect(BrickLink.WebPage.wantedList(7).absoluteString == "https://www.bricklink.com/v2/wanted/edit.page?wantedMoreID=7")
    }

    @Test func orderMerge() throws {
        let fetched = try BrickLink.Order.parseOrders(accountFixture("orders-received.xml"), catalog: nil)
        var cached = try BrickLink.Order.parseOrders(accountFixture("orders-placed.xml"), catalog: nil)
        var old = fetched[3]
        old.status = .paid
        old.address = "somewhere"
        cached.append(old)
        let merged = BrickLinkAccount.merge(fetched, into: cached)
        #expect(merged.map(\.id) == Self.allOrderIDs)
        #expect(merged[1].id == "21000001")
        #expect(merged[1].status == .shipped)
        #expect(merged[1].address == "somewhere")
    }
}

// MARK: - Against stubbed bricklink.com

/// Routes `www.bricklink.com` by path; counts session creations.
@MainActor @Suite(.serialized) struct AccountNetworkTests {
    static let siteHost = "www.bricklink.com"
    static let authHost = "account.prod.member.bricklink.info"

    typealias Route = @Sendable (URLRequest, String) -> (Int, [String: String], Data)

    func serve(session: Int = 200, _ routes: [String: Route]) {
        let sessionData = (try? accountFixture("session.json")) ?? Data()
        HostStub.serve(Self.authHost) { _, _ in (session, session == 200 ? sessionData : Data("{\"error\":\"invalid\"}".utf8)) }
        HostStub.serveWithHeaders(Self.siteHost) { request, body in
            let path = request.url?.path() ?? ""
            guard let route = routes[path] else { return (404, [:], Data()) }
            return route(request, body.map { String(decoding: $0, as: UTF8.self) } ?? request.url?.query() ?? "")
        }
    }

    static func ok(_ name: String) -> Route {
        let data = (try? accountFixture(name)) ?? Data()
        return { _, _ in (200, [:], data) }
    }

    func makeAccount(token: String? = validToken, cache: URL? = nil) -> (BrickLinkAccount, BrickLink.InMemoryCredentialStore) {
        let credentials = BrickLink.InMemoryCredentialStore(credential: token)
        let account = BrickLinkAccount(service: BrickLink.AccountClient(session: HostStub.session), credentials: credentials,
                                       orderCacheURL: cache)
        return (account, credentials)
    }

    func sessionRequests() -> [(URLRequest, Data?)] { HostStub.requests(Self.authHost) }
    func siteRequests() -> [(URLRequest, Data?)] { HostStub.requests(Self.siteHost) }

    @Test func signInChecksAndStoresToken() async throws {
        serve([:])
        let (account, credentials) = makeAccount(token: nil)
        await account.start()
        #expect(!account.isSignedIn)
        await #expect(throws: BrickLink.AccountError.malformedCredentials) { try await account.signIn(["accessToken": "nope"]) }
        #expect(sessionRequests().isEmpty)

        try await account.signIn(["accessToken": " \(validToken)\n"])
        #expect(credentials.credential() == validToken)
        #expect(account.isSignedIn)
        #expect(account.isAuthenticated)
        #expect(account.authenticationError == nil)

        let (request, body) = try #require(sessionRequests().first)
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "x-bl-tpa-client-id") == BrickLink.AccountClient.clientID)
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        let bodyData = try #require(body)
        let json = try #require(try JSONSerialization.jsonObject(with: bodyData) as? [String: String])
        #expect(json == ["clientId": BrickLink.AccountClient.clientID, "clientToken": validToken])
    }

    @Test func rejectedTokenIsNotStored() async throws {
        serve(session: 401, [:])
        let (account, credentials) = makeAccount(token: nil)
        await #expect(throws: BrickLink.AccountError.self) { try await account.signIn(["accessToken": validToken]) }
        #expect(credentials.credential() == nil)
        #expect(!account.isSignedIn)
        #expect(!account.isAuthenticated)
        #expect(account.authenticationError != nil)
    }

    @Test func storeDownload() async throws {
        serve(["/invExcelFinal.asp": Self.ok("store.xml")])
        let (account, _) = makeAccount()
        await account.start()
        // Two callers share one download.
        async let a = account.updateStore()
        async let b = account.updateStore()
        let (ra, rb) = try await (a, b)
        #expect(ra.lots.count == 5)
        #expect(rb.lots.count == 5)
        #expect(account.store.value?.currencyCode == "USD")
        #expect(account.store.status == .idle)
        #expect(account.store.lastUpdated != nil)
        #expect(account.isAuthenticated)

        #expect(sessionRequests().count == 1)
        let requests = siteRequests()
        #expect(requests.count == 1)
        let (request, body) = try #require(requests.first)
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "x-bl-session-token") == "5e55i0n-t0ken")
        #expect(request.value(forHTTPHeaderField: "x-bl-tpa-client-id") == BrickLink.AccountClient.clientID)
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/x-www-form-urlencoded")
        let form = String(decoding: try #require(body), as: UTF8.self)
        #expect(form.contains("viewType=x"))
        #expect(form.contains("invStock=Y"))
    }

    @Test func lostSessionSignsInAgain() async throws {
        let bounced = Bounce()
        serve(["/v2/globalcart.page": { request, body in
            if bounced.first() {
                return (302, ["Location": "https://www.bricklink.com/v2/login.page?auth/sign-in?logInTo=x"], Data())
            }
            return (200, [:], (try? accountFixture("globalcart.html")) ?? Data())
        }])
        let (account, _) = makeAccount()
        await account.start()
        let carts = try await account.updateCarts()
        #expect(carts.count == 3)
        #expect(sessionRequests().count == 2)
        #expect(siteRequests().count == 2)
    }

    @Test func persistentRejectionFails() async throws {
        serve(["/v2/globalcart.page": { _, _ in (401, [:], Data()) }])
        let (account, _) = makeAccount()
        await account.start()
        await #expect(throws: BrickLink.AccountError.self) { try await account.updateCarts() }
        guard case .failed = account.carts.status else { Issue.record("expected failed status"); return }
        #expect(!account.isAuthenticated)
        #expect(account.authenticationError != nil)
        #expect(sessionRequests().count == 2)
    }

    @Test func noTokenMeansNoRequests() async throws {
        serve([:])
        let (account, _) = makeAccount(token: nil)
        await account.start()
        await #expect(throws: BrickLink.AccountError.notSignedIn) { try await account.updateWantedLists() }
        #expect(sessionRequests().isEmpty)
        #expect(siteRequests().isEmpty)
    }

    @Test func ordersAreFetchedMergedAndCached() async throws {
        let folder = try TemporaryFolder()
        let cache = folder.url.appending(path: "orders.plist")
        serve([
            "/orderExcelFinal.asp": { _, form in
                form.contains("orderType=received") ? (200, [:], (try? accountFixture("orders-received.xml")) ?? Data())
                    : (200, [:], (try? accountFixture("orders-placed.xml")) ?? Data())
            },
            "/orderDetail.asp": Self.ok("order-detail.html"),
        ])
        let (account, _) = makeAccount(cache: cache)
        await account.start()
        let from = BrickLink.Day(year: 2026, month: 9, day: 1), to = BrickLink.Day(year: 2026, month: 11, day: 29)
        let orders = try await account.updateOrders(.dates(from: from, to: to))
        #expect(orders.map(\.id) == AccountParsingTests.allOrderIDs)
        let forms = siteRequests().map { String(decoding: $0.1 ?? Data(), as: UTF8.self) }
        #expect(forms.count == 2)
        #expect(forms.allSatisfy { $0.contains("getOrders=date&fMM=9&fDD=1&fYY=2026&tMM=11&tDD=29&tYY=2026") })
        #expect(Set(forms.map { $0.contains("orderType=received") }) == [true, false])

        #expect(account.orders(kind: .placed).map(\.id) == ["20999999"])
        #expect(account.orders(status: [.pending, .shipped]).map(\.id) == ["31000003", "21000001"])
        #expect(account.orders(from: BrickLink.Day(year: 2026, month: 11, day: 21)).map(\.id) == ["31000003"])

        let order = try #require(orders.first { $0.id == "20999999" })
        let withAddress = try await account.fetchAddress(for: order)
        #expect(withAddress.address == "John Roe\n2 Side Rd\nTownsville\nON A1A 1A1\nCanada")
        #expect(account.orders.value?.first { $0.id == order.id }?.phone == "")
        let detail = try #require(siteRequests().last?.0.url)
        #expect(detail.absoluteString == "https://www.bricklink.com/orderDetail.asp?ID=20999999")

        let (inventory, _) = try await account.inventory(for: orders[1])
        #expect(inventory.orderID == "21000001")
        #expect(inventory.lots.count == 2)

        // Nothing new: BrickLink bounces to `error=EOF`; the cache stays.
        serve(["/orderExcelFinal.asp": { _, _ in
            (302, ["Location": "orderExcel.asp?error=EOF&fMM=8&fDD=31&fYY=2026&tMM=11&tDD=29&tYY=2026&getOrders=date&orderType=placed"], Data())
        }])
        #expect(try await account.updateOrders(.id("1")).count == 5)
        await account.flushOrderCache()

        let (reopened, _) = makeAccount(cache: cache)
        await reopened.start()
        #expect(reopened.orders.value?.map(\.id) == AccountParsingTests.allOrderIDs)
        #expect(reopened.orders.value?.first { $0.id == "20999999" }?.address == "John Roe\n2 Side Rd\nTownsville\nON A1A 1A1\nCanada")
        #expect(reopened.orders.lastUpdated != nil)

        try await reopened.signOut()
        #expect(reopened.orders.value == nil)
        #expect(!FileManager.default.fileExists(atPath: cache.path(percentEncoded: false)))
    }

    @Test func otherOrderErrorsFail() async throws {
        serve(["/orderExcelFinal.asp": { _, _ in (302, ["Location": "/maintenance.asp"], Data()) }])
        let (account, _) = makeAccount()
        await account.start()
        await #expect(throws: BrickLink.AccountError.http(302)) { try await account.updateOrders(.lastDays(7)) }
    }

    @Test func cartsAndWantedLists() async throws {
        serve([
            "/v2/globalcart.page": Self.ok("globalcart.html"),
            "/ajax/renovate/cart/getStoreCart.ajax": Self.ok("storecart.json"),
            "/v2/wanted/list.page": Self.ok("wantedlists.html"),
            "/files/clone/wanted/downloadXML.file": Self.ok("wantedlist.xml"),
        ])
        let (account, _) = makeAccount()
        await account.start()
        let carts = try await account.updateCarts()
        let (cartInventory, _) = try await account.inventory(for: carts[1])
        #expect(cartInventory.currencyCode == "USD")
        #expect(cartInventory.lots.count == 3)
        let cartForm = String(decoding: try #require(siteRequests().last?.1), as: UTF8.self)
        #expect(cartForm == "sid=222")

        let lists = try await account.updateWantedLists()
        #expect(account.wantedLists.value?.count == 4)
        let (wanted, _) = try await account.inventory(for: lists[0])
        #expect(wanted.lots.count == 4)
        let wantedForm = String(decoding: try #require(siteRequests().last?.1), as: UTF8.self)
        #expect(wantedForm == "wantedMoreID=1001")

        try await account.signOut()
        #expect(account.carts.value == nil)
        #expect(account.wantedLists.value == nil)
        #expect(!account.isSignedIn)
    }

    @Test func workingCopies() async throws {
        let folder = try TemporaryFolder()
        serve([
            "/invExcelFinal.asp": Self.ok("store.xml"),
            "/orderExcelFinal.asp": { _, form in
                form.contains("orderType=received") ? (200, [:], (try? accountFixture("orders-received.xml")) ?? Data())
                    : (200, [:], (try? accountFixture("orders-placed.xml")) ?? Data())
            },
            "/v2/globalcart.page": Self.ok("globalcart.html"),
            "/ajax/renovate/cart/getStoreCart.ajax": Self.ok("storecart.json"),
        ])
        let (account, _) = makeAccount()
        let copies = folder.url.appending(path: "BrickLink")
        func makeWorkspace(account: BrickLinkAccount) -> Workspace {
            Workspace(catalog: CatalogStore(source: BrickStoreCatalogSource(remote: URL(string: "https://db.stub/db")!), directory: folder.url.appending(path: "DB"),
                                              session: HostStub.session),
                      library: Library(folderURL: folder.url.appending(path: "Library")),
                      recents: RecentFiles(defaults: UserDefaults(suiteName: "BrickStoreKitTests-\(UUID().uuidString)")!),
                      account: account, brickLinkFolderURL: copies)
        }
        let workspace = makeWorkspace(account: account)
        // No catalog: documents load without one.
        HostStub.serve("db.stub") { _, _ in (404, Data()) }
        workspace.catalog.start()
        await account.start()

        // Opening downloads once; the document is titled after the source and edits like any other.
        let store = try await workspace.open(.store)
        #expect(store == .brickLink(.store))
        #expect(try await workspace.open(.store) == store)
        #expect(siteRequests().count == 1)
        let document = try #require(workspace.document(for: store))
        #expect(document.title == "Store Inventory")
        while document.state != .ready { await Task.yield() } // the workspace loads it
        #expect(document.inventory.lots.count == 5)
        #expect(document.inventory.lots[0].lotID == 400_000_001)
        #expect(document.purpose == .store && !document.canChangePurpose)
        let lot = document.inventory.lots[3].id
        try document.apply(.modify(field: .quantity, operation: .set(to: 1), lots: Set([lot])))
        #expect(document.inventory.changedLots.count == 1)
        await document.save()

        // Refreshing merges: BrickLink didn't change the lot, so the pending edit survives.
        guard case let .merged(report) = try await workspace.refresh(.store) else { Issue.record("not merged"); return }
        #expect(report.pending == 1 && report.storeChanges == 0)
        #expect(document.inventory.changedLots.map(\.id) == [lot])
        #expect(document.undoActionName == "Update from BrickLink")

        // Working copies survive relaunching (the index), and a new download replaces the edits.
        let relaunched = makeWorkspace(account: makeAccount().0)
        #expect(relaunched.title(for: store) == "Store Inventory")
        try await workspace.download(.store)
        #expect(document.inventory.changedLots.isEmpty)
        #expect(!document.canUndo)

        // Orders and carts: looked up (and downloaded) by id.
        let order = try await workspace.open(.order("21000001"))
        #expect(workspace.title(for: order)?.hasPrefix("Order #21000001") == true)
        let orderDocument = try #require(workspace.document(for: order))
        while orderDocument.state != .ready { await Task.yield() }
        #expect(orderDocument.inventory.lots.count == 2)
        #expect(orderDocument.purpose == .store) // a received order: lots sold from the store
        let cart = try await workspace.open(.cart(sellerID: 222))
        #expect(workspace.purpose(for: .cart(sellerID: 222)) == .purchase)
        let saved = try await workspace.saveToLibrary(.cart(sellerID: 222))
        guard case let .library(savedName) = saved else { Issue.record("not a library id"); return }
        let savedURL = try #require(workspace.library.url(forFileName: savedName))
        #expect(try BrickLink.Inventory(bsx: Data(contentsOf: savedURL), catalog: nil).purpose == .purchase)
        #expect(workspace.library.items.map(\.id) == [saved])
        #expect(workspace.title(for: saved) == workspace.title(for: cart))
        await #expect(throws: BrickLink.AccountError.notFound("This cart")) { try await workspace.open(.cart(sellerID: 1)) }

        // Refreshing a read-only copy replaces it; an edited one is saved to the library first.
        #expect(try await workspace.refresh(.order("21000001")) == .replaced)
        try orderDocument.apply(.modify(field: .quantity, operation: .set(to: 99), lots: Set([orderDocument.inventory.lots[0].id])))
        guard case let .replacedAfterSaving(edited) = try await workspace.refresh(.order("21000001")) else { Issue.record("not saved"); return }
        #expect(workspace.library.items.count == 2 && workspace.library.items.map(\.id).contains(edited))
        #expect(!orderDocument.inventory.hasChanges)

        try await workspace.signOut()
        #expect(workspace.brickLinkCopies.isEmpty)
        #expect(workspace.document(for: store) == nil)
        #expect(!FileManager.default.fileExists(atPath: copies.path(percentEncoded: false)))
        #expect(workspace.library.items.count == 2)
    }

    /// After an upload, `syncStore()` re-downloads the store: what BrickLink accepted clears, the rest stays changed.
    @Test func syncStoreAfterUpload() async throws {
        let folder = try TemporaryFolder()
        let original = String(decoding: try accountFixture("store.xml"), as: UTF8.self)
        func serveStore(_ xml: String, session: Int = 200) { serve(session: session, ["/invExcelFinal.asp": { _, _ in (200, [:], Data(xml.utf8)) }]) }
        serveStore(original)
        let (account, _) = makeAccount()
        let workspace = Workspace(catalog: CatalogStore(source: BrickStoreCatalogSource(remote: URL(string: "https://db.stub/db")!), directory: folder.url.appending(path: "DB"),
                                                          session: HostStub.session),
                                  library: Library(folderURL: folder.url.appending(path: "Library")),
                                  recents: RecentFiles(defaults: UserDefaults(suiteName: "BrickStoreKitTests-\(UUID().uuidString)")!),
                                  account: account, brickLinkFolderURL: folder.url.appending(path: "BrickLink"))
        HostStub.serve("db.stub") { _, _ in (404, Data()) }
        workspace.catalog.start()
        await account.start()

        let id = try await workspace.open(.store)
        let document = try #require(workspace.document(for: id))
        document.autosaveDelay = nil
        while document.state != .ready { await Task.yield() } // the workspace loads it
        let lots = document.inventory.lots.map(\.id)
        try document.apply(.modify(field: .quantity, operation: .set(to: 5), lots: Set([lots[0]]))) // 2 → 5
        try document.apply(.modify(field: .quantity, operation: .set(to: 3), lots: Set([lots[1]]))) // 1 → 3

        #expect(document.inventory.changedLots.count == 2)

        // Auth failure (the session is rejected and so is the access token): nothing changes.
        serve(session: 401, ["/invExcelFinal.asp": { _, _ in (401, [:], Data()) }])
        await #expect(throws: BrickLink.AccountError.self) { try await workspace.syncStore() }
        #expect(document.inventory.changedLots.count == 2)

        // Partial: only the first lot's quantity landed.
        serveStore(original.replacing("<QTY>2</QTY>", with: "<QTY>5</QTY>"))
        var report = try await workspace.syncStore()
        #expect(report.synced == 1 && report.pending == 1)
        #expect(document.inventory.changedLots.map(\.id) == [lots[1]])
        #expect(document.undoActionName == "Update from BrickLink")

        // Success.
        let parts = original.replacing("<QTY>2</QTY>", with: "<QTY>5</QTY>").split(separator: "<LOTID>400000003</LOTID>", maxSplits: 1)
        serveStore(parts[0].replacing("<QTY>1</QTY>", with: "<QTY>3</QTY>") + "<LOTID>400000003</LOTID>" + parts[1])
        report = try await workspace.syncStore()
        #expect(report.synced == 1 && report.pending == 0)
        #expect(document.inventory.changedLots.isEmpty)
        #expect(document.inventory.lots.map(\.id) == lots)
    }
}

/// True exactly once.
final class Bounce: Sendable {
    private let done = Mutex(false)
    func first() -> Bool { done.withLock { let first = !$0; $0 = true; return first } }
}

// MARK: - With the real catalog

@Suite struct AccountCatalogTests {
    @Test func downloadedLotsResolve() async throws {
        let (db, _) = try await Fixture.catalog.value
        let store = try BrickLink.importXML(accountFixture("store.xml"), source: .store, catalog: db)
        #expect(store.report == BrickLink.ParseReport())
        #expect(store.lots[0].item?.id == "2335")
        #expect(store.lots[3].item?.id == "3001")
        #expect(store.lots[3].color?.id == 5)

        let (lots, report) = try BrickLink.Cart.parseStoreCart(accountFixture("storecart.json"), catalog: db)
        #expect(report.invalidLotCount == 1)
        #expect(lots[0].item?.id == "3001")
        #expect(lots[1].item?.id == "10179-1")
        #expect(lots[1].subCondition == .complete)
        #expect(lots[2].isIncomplete)
        #expect(lots[2].reference.raw.itemID == "nope-xyz")

        let orders = try BrickLink.Order.parseOrders(accountFixture("orders-received.xml"), catalog: db)
        let (recordedInventory, recordedReport) = try orders[0].inventory(catalog: db)
        #expect(recordedReport == BrickLink.ParseReport())
        #expect(recordedInventory.lots[0].item?.id == "sw1178")
        let (orderInventory, orderReport) = try orders[3].inventory(catalog: db)
        #expect(orderReport.invalidLotCount == 0)
        #expect(orderInventory.lots[0].quantity == 1752)

        let wanted = try BrickLink.importXML(accountFixture("wantedlist.xml"), source: .wanted, catalog: db)
        #expect(wanted.report == BrickLink.ParseReport())
        #expect(wanted.purpose == .build)
        #expect(wanted.lots.contains { $0.have == 2 && $0.quantity == 2 })
        #expect(wanted.lots.wantedListXML().contains("<QTYFILLED>2</QTYFILLED>"))
    }

    /// Everything the demo account serves parses, and every lot is a real catalog item and color.
    @MainActor @Test func demoAccount() async throws {
        let (db, _) = try await Fixture.catalog.value
        #expect(BrickLink.AccountClient.isWellFormed(accessToken: BrickLink.AccountClient.demoAccessToken))
        let account = BrickLinkAccount(service: BrickLink.AccountClient(), credentials: BrickLink.InMemoryCredentialStore(), orderCacheURL: nil)
        account.catalog = { db }
        try await account.signIn(["accessToken": " demo\n"])
        #expect(account.isDemo && account.isAuthenticated)

        let store = try await account.updateStore()
        #expect(store.lots.count > 20)
        #expect(store.report == BrickLink.ParseReport())

        let orders = try await account.updateOrders()
        #expect(orders.contains { $0.kind == .received } && orders.contains { $0.kind == .placed })
        #expect(orders.first?.date == BrickLink.Day(.now))
        for order in orders {
            let (inventory, report) = try await account.inventory(for: order)
            #expect(report == BrickLink.ParseReport(), "order \(order.id)")
            #expect(inventory.lots.count == order.lotCount)
        }
        let address = try await account.fetchAddress(for: try #require(orders.first { $0.kind == .placed }))
        #expect(address.address?.hasPrefix("Julie Tremblay\n") == true)

        let carts = try await account.updateCarts()
        #expect(carts.count == 2 && carts[0].currencyCode == "CAD")
        for cart in carts {
            let (inventory, report) = try await account.inventory(for: cart)
            #expect(report == BrickLink.ParseReport(), "cart \(cart.storeName)")
            #expect(inventory.lots.count == cart.lotCount)
        }

        let lists = try await account.updateWantedLists()
        #expect(lists.count == 3)
        for list in lists {
            let (inventory, report) = try await account.inventory(for: list)
            #expect(report == BrickLink.ParseReport(), "wanted list \(list.name)")
            #expect(inventory.lots.count == list.lotCount)
        }

        try await account.signOut()
        #expect(!account.isDemo)
    }

    @Test func uploads() async throws {
        let (db, _) = try await Fixture.catalog.value
        var inventory = try BrickLink.importXML(accountFixture("store.xml"), source: .store, catalog: db).inventory
        var upload = inventory.massUpdate(catalog: db)
        #expect(upload.warnings == [.noDifferences])
        #expect(upload.page == BrickLink.WebPage.inventoryUpdate)

        inventory.lots[3].quantity -= 20
        inventory.lots[3].price = 0.2
        upload = inventory.massUpdate(catalog: db)
        #expect(upload.warnings == [])
        #expect(upload.changes.lots == 1 && upload.changes.quantity == 1 && upload.changes.price == 1)
        #expect(upload.changes.otherFields == 0 && upload.changes.removals == 0)
        #expect(upload.xml.contains("<LOTID>401234567</LOTID><QTY>-20</QTY><PRICE>0.200</PRICE>"))
        #expect(!upload.xml.contains("401234568"))

        var added = inventory.lots[3].duplicated()
        added.lotID = inventory.lots[3].lotID
        inventory.lots.append(added)
        #expect(inventory.massUpdate(catalog: db).warnings == [.duplicateLotIDs])
        added.lotID = 0
        inventory.lots[5] = added
        #expect(inventory.massUpdate(catalog: db).warnings == [.lotsWithoutLotID])

        let wanted = inventory.wantedListUpload(wantedListID: 12345)
        #expect(wanted.page == BrickLink.WebPage.wantedListUpload)
        #expect(wanted.xml.contains("<WANTEDLISTID>12345</WANTEDLISTID>"))
        #expect(inventory.massUpload(catalog: db).page == BrickLink.WebPage.inventoryUpload)
    }

    @Test func uploadBatches() {
        let upload = BrickLink.Upload(items: (0 ..< 5).map { "<ITEM>\($0)</ITEM>" }, page: BrickLink.WebPage.inventoryUpdate)
        #expect(upload.xml == "<INVENTORY>" + (0 ..< 5).map { "<ITEM>\($0)</ITEM>" }.joined() + "</INVENTORY>")
        let batches = upload.batches(of: 2)
        #expect(batches.map(\.lots) == [0 ..< 2, 2 ..< 4, 4 ..< 5])
        #expect(batches[2].xml == "<INVENTORY><ITEM>4</ITEM></INVENTORY>")
        #expect(upload.batches(of: 10).map(\.xml) == [upload.xml])
        #expect(BrickLink.Upload(items: [], page: BrickLink.WebPage.inventoryUpdate).xml == "<INVENTORY></INVENTORY>")
    }
}

