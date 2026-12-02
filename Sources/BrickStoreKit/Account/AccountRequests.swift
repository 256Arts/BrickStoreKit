import Foundation

extension BrickLink {
    /// Which orders to download (`Orders::startUpdate`).
    public enum OrderQuery: Hashable, Sendable {
        /// Orders placed on these days (inclusive, BrickLink's calendar).
        case dates(from: Day, to: Day)
        case lastDays(Int)
        case id(String)
    }
}

extension BrickLink.AccountClient {
    private static let site = URL(string: "https://www.bricklink.com")!
    private static func page(_ path: String) -> URL { site.appending(path: path) }

    /// The user's whole store inventory (`Store::startUpdate`): every lot including stockroom ones,
    /// with BrickLink lot ids, so edits can go back as a mass update.
    public func storeInventory(database: BrickLink.Database?) async throws -> BrickLink.XMLImport {
        let response = try await send("POST", Self.page("invExcelFinal.asp"), form: [
            "itemType": "", "catID": "", "colorID": "", "invNew": "", "itemYear": "", "viewType": "x",
            "invStock": "Y", "invStockOnly": "", "invQty": "", "invQtyMin": "0", "invQtyMax": "0",
            "invBrikTrak": "", "invDesc": "",
        ])
        guard response.status == 200 else { throw BrickLink.AccountError.http(response.status) }
        do {
            return try BrickLink.importXML(response.data, source: .store, database: database)
        } catch {
            throw BrickLink.AccountError.invalidResponse("\(error)")
        }
    }

    /// Received and placed orders matching `query` (`Orders::startUpdateInternal`), with their items.
    public func orders(_ query: BrickLink.OrderQuery, database: BrickLink.Database?, today: Date = .now) async throws -> [BrickLink.Order] {
        async let received = orders(kind: .received, query, database: database, today: today)
        async let placed = orders(kind: .placed, query, database: database, today: today)
        return try await received + placed
    }

    private func orders(kind: BrickLink.Order.Kind, _ query: BrickLink.OrderQuery, database: BrickLink.Database?,
                        today: Date) async throws -> [BrickLink.Order] {
        var form: [(String, String)] = [
            ("action", "save"), ("orderType", kind.rawValue), ("viewType", "X"), ("getStatusSel", "I"),
            ("getFiled", "Y"), ("getDetail", "y"), ("getDateFormat", "0"), ("includeMyCost", "Y"),
        ]
        func addDates(_ from: BrickLink.Day, _ to: BrickLink.Day) {
            form += [("getOrders", "date"),
                     ("fMM", String(from.month)), ("fDD", String(from.day)), ("fYY", String(from.year)),
                     ("tMM", String(to.month)), ("tDD", String(to.day)), ("tYY", String(to.year))]
        }
        switch query {
        case let .dates(from, to): addDates(from, to)
        case let .lastDays(n):
            let to = BrickLink.Day(today)
            addDates(to.adding(days: -n), to)
        case let .id(id): form.append(("orderID", id))
        }
        let response = try await send("POST", Self.page("orderExcelFinal.asp"),
                                      fields: form, followRedirects: false)
        // No matching orders: BrickLink redirects to an error page with `error=EOF`.
        if response.status != 200 {
            if let location = response.location,
               URLComponents(url: location, resolvingAgainstBaseURL: true)?.queryItems?.contains(where: { $0.name == "error" && $0.value == "EOF" }) == true {
                return []
            }
            throw BrickLink.AccountError.http(response.status)
        }
        do {
            return try BrickLink.Order.parseOrders(response.data, database: database)
        } catch let error as BrickLink.AccountError {
            throw error
        } catch {
            throw BrickLink.AccountError.invalidResponse("\(error)")
        }
    }

    /// The other party's name/address and phone from the order page (`Orders::startUpdateAddress`).
    public func addressAndPhone(for order: BrickLink.Order) async throws -> (address: String, phone: String)? {
        let response = try await send("GET", Self.page("orderDetail.asp"), form: ["ID": order.id])
        return BrickLink.Order.parseAddressAndPhone(kind: order.kind, html: response.data)
    }

    /// All non-empty shopping carts (`Carts::startUpdate`).
    public func carts() async throws -> [BrickLink.Cart] {
        let response = try await send("POST", Self.page("v2/globalcart.page"))
        return try BrickLink.Cart.parseGlobalCart(response.data)
    }

    /// The lots in one store's cart (`Carts::startFetchLots`) as a new inventory in the cart's currency.
    public func inventory(for cart: BrickLink.Cart, database: BrickLink.Database?) async throws
        -> (inventory: BrickLink.Inventory, report: BrickLink.ParseReport) {
        let response = try await send("POST", Self.page("ajax/renovate/cart/getStoreCart.ajax"), form: ["sid": String(cart.sellerID)])
        let (lots, report) = try BrickLink.Cart.parseStoreCart(response.data, database: database)
        return (BrickLink.Inventory(lots: lots, currencyCode: cart.currencyCode.isEmpty ? "USD" : cart.currencyCode), report)
    }

    /// All non-empty wanted lists (`WantedLists::startUpdate`).
    public func wantedLists() async throws -> [BrickLink.WantedList] {
        let response = try await send("POST", Self.page("v2/wanted/list.page"))
        return try BrickLink.WantedList.parseWantedLists(response.data)
    }

    /// The lots of one wanted list (`WantedLists::startFetchLots`): `MINQTY` as quantity, `MAXPRICE` as price.
    public func inventory(for wantedList: BrickLink.WantedList, database: BrickLink.Database?) async throws
        -> (inventory: BrickLink.Inventory, report: BrickLink.ParseReport) {
        let response = try await send("POST", Self.page("files/clone/wanted/downloadXML.file"),
                                      form: ["wantedMoreID": String(wantedList.id)])
        do {
            let result = try BrickLink.importXML(response.data, source: .wanted, database: database)
            return (result.inventory, result.report)
        } catch {
            throw BrickLink.AccountError.invalidResponse("\(error)")
        }
    }
}
