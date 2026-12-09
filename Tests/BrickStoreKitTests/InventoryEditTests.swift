import Foundation
import Testing
@testable import BrickCore
@testable import BrickInventoryTools
@testable import BrickStoreKit

private typealias Edit = BrickLink.InventoryEdit

private func lot(quantity: Int = 1, price: Double = 0, cost: Double = 0, remarks: String = "") -> BrickLink.Lot {
    var lot = BrickLink.Lot()
    lot.quantity = quantity
    lot.price = price
    lot.cost = cost
    lot.remarks = remarks
    return lot
}

private func lot(_ db: BrickLink.Catalog, _ type: Character, _ id: String, color: UInt32 = 0, quantity: Int = 1,
                 price: Double = 0, condition: BrickLink.Condition = .new) throws -> BrickLink.Lot {
    let item: BrickLink.Item = try #require(db.item(typeID: type, id: id))
    let color: BrickLink.Color = try #require(db.color(id: color))
    var lot = BrickLink.Lot(item: item, color: color)
    lot.quantity = quantity
    lot.price = price
    lot.condition = condition
    return lot
}

private func near(_ a: Double, _ b: Double) -> Bool { abs(a - b) < 1e-9 }

// MARK: - Without a catalog

@Suite struct InventoryEditTests {
    @Test func fieldEditsOnlyTouchTargetsAndReportChanges() throws {
        var inventory = BrickLink.Inventory(lots: [lot(quantity: 2), lot(quantity: 3), lot(quantity: 4)])
        let ids: Set = [inventory.lots[0].id, inventory.lots[2].id]

        var result = try inventory.apply(.setNumber(.quantity, 10, lots: ids))
        #expect(result.changedLots == 2)
        #expect(inventory.lots.map(\.quantity) == [10, 3, 10])

        result = try inventory.apply(.setNumber(.quantity, 10, lots: ids))
        #expect(result.isEmpty)

        try inventory.apply(.setNumber(.quantityDiff, -1, lots: ids))
        #expect(inventory.lots.map(\.quantity) == [1, 3, 3])

        try inventory.apply(.setText(.remarks, "A1", lots: ids))
        try inventory.apply(.set([.status(.extra), .stockroom(.b), .tierPrice(1, .init(quantity: 5, price: -2))], lots: ids))
        #expect(inventory.lots.map(\.remarks) == ["A1", "", "A1"])
        #expect(inventory.lots[2].status == .extra && inventory.lots[2].stockroom == .b)
        #expect(inventory.lots[2].tierPrices[1] == .init(quantity: 5, price: 0))

        // Wrong field kinds are ignored rather than trapping.
        #expect(try inventory.apply(.setNumber(.remarks, 1, lots: ids)).isEmpty)
        #expect(try inventory.apply(.setText(.price, "1", lots: ids)).isEmpty)
    }

    @Test func actionNames() {
        #expect(Edit.setNumber(.price, 1, lots: []).actionName == "Edit Price")
        #expect(Edit.set([.price(1)], lots: []).actionName == "Edit Price")
        #expect(Edit.set([.price(1), .cost(2)], lots: []).actionName == "Edit Lots")
        #expect(Edit.remove([UUID()]).actionName == "Delete Lot")
        #expect(Edit.duplicate([UUID(), UUID()]).actionName == "Duplicate Lots")
    }

    @Test func addInsertRemoveDuplicate() throws {
        var inventory = BrickLink.Inventory(lots: [lot(quantity: 1), lot(quantity: 2)])
        let (a, b) = (inventory.lots[0].id, inventory.lots[1].id)

        let new = lot(quantity: 9)
        var result = try inventory.apply(.insert([new], after: a))
        #expect(inventory.lots.map(\.quantity) == [1, 9, 2])
        #expect(result.insertedLots.count == 1 && result.insertedLots[0] != new.id) // fresh identity
        #expect(inventory.lots[1].dateAdded != nil)
        #expect(inventory.addedLots.map(\.id) == result.insertedLots)

        result = try inventory.apply(.add([lot(quantity: 5)]))
        #expect(inventory.lots.last?.quantity == 5)

        result = try inventory.apply(.duplicate([a, b]))
        #expect(inventory.lots.map(\.quantity) == [1, 1, 9, 2, 2, 5])
        #expect(result.insertedLots == [inventory.lots[1].id, inventory.lots[4].id])

        result = try inventory.apply(.remove([a, b, UUID()]))
        #expect(result.changedLots == 2)
        #expect(inventory.lots.map(\.quantity) == [1, 9, 2, 5])
    }

    @Test func prices() throws {
        var l = lot(price: 10)
        l.tierPrices = [.init(quantity: 10, price: 8), .init(quantity: 20, price: 6), .init()]
        var inventory = BrickLink.Inventory(lots: [l, lot(price: 1.234)])
        let all = Set(inventory.lots.map(\.id))

        try inventory.apply(.adjustPrices(all, by: .percent(10), includingTierPrices: true))
        #expect(near(inventory.lots[0].price, 11))
        #expect(near(inventory.lots[0].tierPrices[0].price, 8.8))
        #expect(near(inventory.lots[1].price, 1.3574))

        try inventory.apply(.adjustPrices(all, by: .fixed(-2)))
        #expect(near(inventory.lots[0].price, 9))
        #expect(near(inventory.lots[0].tierPrices[0].price, 8.8)) // tiers untouched
        #expect(inventory.lots[1].price == 0) // clamped

        #expect(try inventory.apply(.adjustPrices(all, by: .percent(0))).isEmpty)

        inventory.lots[1].price = 1.235
        try inventory.apply(.roundPrices(all))
        #expect(near(inventory.lots[1].price, 1.24))

        try inventory.apply(.setTierPricesRelative(all, percentOff: [10, 0, 50]))
        #expect(near(inventory.lots[0].tierPrices[0].price, 8.1))
        #expect(near(inventory.lots[0].tierPrices[1].price, 6 * 1.1)) // 0 = unchanged
        #expect(near(inventory.lots[0].tierPrices[2].price, 4.5))
    }

    @Test func costs() throws {
        var inventory = BrickLink.Inventory(lots: [lot(quantity: 2, price: 3, cost: 1.004), lot(quantity: 1, price: 4)])
        let all = Set(inventory.lots.map(\.id))
        try inventory.apply(.roundCosts(all))
        #expect(inventory.lots[0].cost == 1)
        try inventory.apply(.adjustCosts(all, by: .fixed(0.5)))
        #expect(inventory.lots.map(\.cost) == [1.5, 0.5])

        // 20 spread over totals of 6 and 4: unit costs keep the price ratio and add up to 20.
        try inventory.apply(.spreadCost(all, amount: 20))
        #expect(near(inventory.lots[0].cost, 6))
        #expect(near(inventory.lots[1].cost, 8))
        #expect(near(inventory.lots.reduce(0) { $0 + $1.cost * Double($1.quantity) }, 20))
    }

    @Test func previewLeavesInventoryAloneAndComparesScopeTotals() throws {
        let inventory = BrickLink.Inventory(lots: [lot(quantity: 2, price: 3, cost: 1), lot(quantity: 1, price: 4), lot(quantity: 5, price: 1)])
        let scope: Set = [inventory.lots[0].id, inventory.lots[1].id]

        let preview = try Edit.adjustPrices(scope, by: .percent(50)).preview(on: inventory, scope: scope)
        #expect(preview.result.changedLots == 2)
        #expect(preview.before.lots == 2 && preview.before.items == 3)
        #expect(near(preview.before.value, 10) && near(preview.after.value, 15))
        #expect(near(preview.before.cost, 2) && near(preview.after.cost, 2))
        #expect(inventory.lots.map(\.price) == [3, 4, 1])

        #expect(try Edit.roundPrices(scope).preview(on: inventory, scope: scope).isEmpty)
        #expect(throws: BrickLink.InventoryEditError.quantitiesNotDivisible(lots: 1, divisor: 2)) {
            try Edit.divideQuantities(scope, by: 2).preview(on: inventory, scope: scope)
        }

        // Duplicates are inserted lots, so they count towards the scope's totals.
        let duplicated = try Edit.duplicate([inventory.lots[2].id]).preview(on: inventory, scope: [inventory.lots[2].id])
        #expect(duplicated.before.items == 5 && duplicated.after.items == 10)

        let converted = try Edit.changeCurrency(to: "EUR", rate: 0.5).preview(on: inventory)
        #expect(converted.currencyCode == "USD" && converted.newCurrencyCode == "EUR")
        #expect(near(converted.before.value, 15) && near(converted.after.value, 7.5))
    }

    @Test func previewProposesEachChangedLot() throws {
        let inventory = BrickLink.Inventory(lots: [lot(quantity: 2, price: 3), lot(quantity: 1, price: 4), lot(quantity: 5, price: 1)])
        let ids = inventory.lots.map(\.id)

        let preview = try Edit.adjustPrices([ids[0], ids[1]], by: .percent(50)).preview(on: inventory, scope: [ids[0], ids[1]])
        #expect(Set(preview.proposedLots.keys) == [ids[0], ids[1]])
        #expect(preview.proposedLots[ids[0]]?.price == 4.5 && preview.proposedLots[ids[1]]?.price == 6)
        #expect(preview.removedLots.isEmpty)
        #expect(try Edit.roundPrices([ids[0]]).preview(on: inventory).proposedLots.isEmpty)
    }

    @Test func previewRanksNotablePriceChangesByLogScaledScore() throws {
        // Scores: $2 → $4 1.10, $50 → $40 0.48, $0.01 → $0.03 0.04, $100 → $102 0.02, $0 → $5 unscored.
        let inventory = BrickLink.Inventory(lots: [0.01, 100, 2, 50, 0].map { lot(price: $0) })
        let ids = inventory.lots.map(\.id)
        let newPrices = [0.03, 102, 4, 40, 5]
        let edit = Edit.applySuggestedPrices(Set(ids), prices: Dictionary(uniqueKeysWithValues: zip(ids, newPrices)))

        let preview = try edit.preview(on: inventory)
        #expect(preview.priceChanges.count == 5)
        #expect(preview.notablePriceChanges(limit: 3).map(\.id) == [ids[2], ids[3], ids[0]])
        #expect(preview.notablePriceChanges(limit: 10).count == 4)

        let converted = try Edit.changeCurrency(to: "EUR", rate: 0.5).preview(on: inventory)
        #expect(converted.priceChanges.isEmpty)
    }

    // MARK: Number entry

    @Test(arguments: [
        ("+10%", BrickLink.NumberEntry.percent(10)), ("-10 %", .percent(-10)), ("-0.05", .add(-0.05)), ("+2", .add(2)),
        ("−1", .add(-1)), ("×2", .multiply(2)), ("x 2", .multiply(2)), ("*1.5", .multiply(1.5)), ("/2", .divide(2)),
        ("÷4", .divide(4)), ("12.5", .value(12.5)), ("=-5", .value(-5)), (" 3 ", .value(3)), ("1,234.5", .value(1234.5)),
    ])
    func parsesNumberEntries(text: String, entry: BrickLink.NumberEntry) {
        #expect(BrickLink.NumberEntry(text, locale: Locale(identifier: "en_US")) == entry)
    }

    @Test func rejectsInvalidNumberEntries() {
        for text in ["", "abc", "10%", "/0", "×", "+-2", "--1", "×10%"] {
            #expect(BrickLink.NumberEntry(text, locale: Locale(identifier: "en_US")) == nil, "\(text)")
        }
        #expect(BrickLink.NumberEntry("+0,5", locale: Locale(identifier: "de_DE")) == .add(0.5))
    }

    @Test func enteredNumbersApplyToEachLot() throws {
        var inventory = BrickLink.Inventory(lots: [lot(quantity: 2, price: 10), lot(quantity: 3, price: 4)])
        let ids = Set(inventory.lots.map(\.id))

        try inventory.apply(.enter(.percent(10), in: .price, lots: ids))
        #expect(inventory.lots.map(\.price).map { ($0 * 100).rounded() } == [1100, 440])
        try inventory.apply(.enter(.add(-0.4), in: .price, lots: ids))
        #expect(near(inventory.lots[1].price, 4))
        try inventory.apply(.enter(.multiply(2), in: .quantity, lots: ids))
        #expect(inventory.lots.map(\.quantity) == [4, 6])
        try inventory.apply(.enter(.divide(2), in: .quantity, lots: ids))
        #expect(inventory.lots.map(\.quantity) == [2, 3])
        #expect(throws: BrickLink.InventoryEditError.quantitiesNotDivisible(lots: 1, divisor: 2)) {
            try inventory.apply(.enter(.divide(2), in: .quantity, lots: ids))
        }
        try inventory.apply(.enter(.percent(50), in: .quantity, lots: ids))
        #expect(inventory.lots.map(\.quantity) == [3, 5])
        try inventory.apply(.enter(.value(7), in: .quantity, lots: ids))
        #expect(inventory.lots.map(\.quantity) == [7, 7])
        try inventory.apply(.enter(.add(5), in: .sale, lots: ids))
        #expect(inventory.lots.map(\.sale) == [5, 5])
        #expect(Edit.enter(.multiply(2), in: .price, lots: ids).actionName == "Edit Price")
    }

    @Test func quantitiesFailAtomically() throws {
        var inventory = BrickLink.Inventory(lots: [lot(quantity: 4), lot(quantity: 6), lot(quantity: 3)])
        let ids: Set = [inventory.lots[0].id, inventory.lots[1].id]
        try inventory.apply(.divideQuantities(ids, by: 2))
        #expect(inventory.lots.map(\.quantity) == [2, 3, 3])

        #expect(throws: BrickLink.InventoryEditError.quantitiesNotDivisible(lots: 1, divisor: 2)) {
            try inventory.apply(.divideQuantities(ids, by: 2))
        }
        #expect(inventory.lots.map(\.quantity) == [2, 3, 3])

        try inventory.apply(.multiplyQuantities(ids, by: -3))
        #expect(inventory.lots.map(\.quantity) == [-6, -9, 3])
        inventory.lots[0].quantity = 5_000_000
        #expect(throws: BrickLink.InventoryEditError.quantitiesTooLarge(lots: 1, factor: 2)) {
            try inventory.apply(.multiplyQuantities(ids, by: 2))
        }
    }

    @Test func tags() throws {
        var inventory = BrickLink.Inventory(lots: [lot(remarks: "Bin A"), lot(remarks: ""), lot(remarks: "Bin")])
        let all = Set(inventory.lots.map(\.id))
        try inventory.apply(.addTags(.remarks, "Bin A", lots: all))
        // Already there / added / the old text is part of the new one, which replaces it.
        #expect(inventory.lots.map(\.remarks) == ["Bin A", "Bin A", "Bin A"])
        try inventory.apply(.addTags(.remarks, "sale", lots: all))
        #expect(inventory.lots[0].remarks == "Bin A sale")
        try inventory.apply(.removeTags(.remarks, "A", lots: all))
        #expect(inventory.lots[0].remarks == "Bin sale")
        // Whole words only.
        try inventory.apply(.removeTags(.remarks, "sal", lots: all))
        #expect(inventory.lots[0].remarks == "Bin sale")
        #expect(try inventory.apply(.addTags(.price, "x", lots: all)).isEmpty)
    }

    @Test func mergeTagsAndModes() {
        #expect(BrickLink.Lot.mergeTags("b", into: "a") == "a b")
        #expect(BrickLink.Lot.mergeTags("a", into: "a b") == nil)
        #expect(BrickLink.Lot.mergeTags("a b", into: "a") == "a b")
        #expect(BrickLink.Lot.mergeTags("a", into: "") == "a")
        #expect(BrickLink.Lot.mergeTags("", into: "a") == nil)
        #expect(BrickLink.Lot.mergeTags("B02, C03", into: "A01, B02", separator: ", ") == "A01, B02, C03")
        #expect(BrickLink.Lot.mergeTags("Box 3", into: "Box 1", separator: ", ") == "Box 1, Box 3")
        var located = BrickLink.Lot()
        located.remarks = "A01 ,B02,, A01"
        #expect(located.locations() == ["A01", "B02"])

        let modes = BrickLink.FieldMergeModes(.mergeText)
        #expect(modes[.remarks] == .mergeText)
        #expect(modes[.price] == .mergeAverage)
        #expect(modes[.quantity] == .merge)
        #expect(modes[.retain] == .copy)
        #expect(modes[.color] == .ignore)
        #expect(BrickLink.FieldMergeModes(.ignore).isEmpty)
        #expect(BrickLink.FieldMergeModes([.price: .mergeText, .cost: .copy]).modes == [.cost: .copy])
    }

    @Test func changeCurrency() throws {
        var l = lot(price: 2, cost: 1)
        l.tierPrices[0] = .init(quantity: 5, price: 1.5)
        var inventory = BrickLink.Inventory(lots: [l])
        inventory.isLegacyCurrency = true
        let result = try inventory.apply(.changeCurrency(to: "EUR", rate: 0.5))
        #expect(result.changedInventory)
        #expect(inventory.currencyCode == "EUR" && !inventory.isLegacyCurrency)
        #expect(inventory.lots[0].price == 1 && inventory.lots[0].cost == 0.5 && inventory.lots[0].tierPrices[0].price == 0.75)
        #expect(throws: BrickLink.InventoryEditError.self) { try inventory.apply(.changeCurrency(to: "CAD", rate: 0)) }
        #expect(try inventory.apply(.changeCurrency(to: "EUR", rate: 1)).isEmpty)
    }

    @Test func errorsDifferencesAndStatistics() throws {
        var good = lot(quantity: 2, price: 1)
        good.tierPrices = [.init(quantity: 5, price: 1.5), .init(quantity: 3, price: 0.5), .init()]
        var inventory = BrickLink.Inventory(lots: [good])
        // No item and no color, tier 1 not below the price, tier 2 quantity not above tier 1's.
        #expect(inventory.lots[0].errorFields == [.itemID, .color, .tierP1, .tierQ2])

        inventory.lots[0].status = .exclude
        #expect(inventory.lots[0].errorFields.isEmpty)
        inventory.lots[0].status = .include

        try inventory.apply(.set([.price(2), .remarks("x"), .markerText("ignored")], lots: [good.id]))
        let row = inventory.rows()[0]
        #expect(row.differenceFields == [.price, .remarks])
        #expect(row.isChanged(.price) && row.isChanged(.remarks))
        #expect(!row.isChanged(.quantity) && !row.isChanged(.marker) && !row.isChanged(.priceDiff))
        #expect(row.baseRow.map { BrickLink.LotField.price.number($0) } == 1)

        try inventory.apply(.add([lot(quantity: 0, price: 0)]))
        var stats = inventory.statistics
        #expect(stats.lots == 2)
        #expect(stats.differences == 2)
        #expect(stats.errors == 3 + 4) // the new lot: item, color, price, quantity
        stats = BrickLink.Inventory.Statistics(inventory.rows(), ignorePriceAndQuantityErrors: true)
        #expect(stats.errors == 2 + 2)

        let reset = try inventory.apply(.resetDifferenceBase())
        #expect(reset.changedInventory)
        #expect(inventory.statistics.differences == 0)
        #expect(inventory.addedLots.isEmpty)
    }
}

// MARK: - CSV and exchange rates

@Suite struct CSVImportTests {
    @Test func tokenizer() {
        let text = "a,\"b,1\",c\r\n\r\n\"he said \"\"hi\"\"\",x\"y,\"multi\r\nline\"\nlast,"
        let table = BrickLink.CSVImport.tokenize(text)
        #expect(table.rows == [["a", "b,1", "c"], ["he said \"hi\"", "x\"y", "multi\nline"], ["last", ""]])
        #expect(!table.hasUnterminatedQuote && !table.isTruncated)

        let semicolons = BrickLink.CSVImport.tokenize("1;2\n3;4\n5;6", delimiter: ";", maxRecords: 2)
        #expect(semicolons.rows == [["1", "2"], ["3", "4"]])
        #expect(semicolons.isTruncated)
        #expect(BrickLink.CSVImport.tokenize("\"open").hasUnterminatedQuote)
    }

    @Test func guessesMapping() {
        let header = ["Part", "Color", "Color ID", "Element ID", "Qty", "Unit Price", "Condition", "Notes", "Whatever"]
        #expect(BrickLink.CSVImport.guessMapping(header: header)
            == [.itemID, .colorName, .colorID, .pcc, .quantity, .price, .condition, .remarks, .ignore])
    }

    @Test func lotsWithoutCatalogStayIncomplete() {
        let rows = [["Item", "Qty", "Price"], ["3001", "1.234", "1,5"], ["", "2", "3"]]
        var options = BrickLink.CSVImport.Options(locale: Locale(identifier: "de_DE"))
        options.defaultItemType = "P"
        let (lots, report) = BrickLink.CSVImport.lots(from: rows, mapping: [.itemID, .quantity, .price], options: options, catalog: nil)
        #expect(lots.count == 1) // the row without an item is skipped
        #expect(lots[0].quantity == 1234)
        #expect(lots[0].price == 1.5)
        #expect(lots[0].incomplete?.itemID == "3001" && lots[0].incomplete?.itemTypeID == "P")
        #expect(report.invalidLotCount == 1)
    }
}

@MainActor @Suite struct ExchangeRatesTests {
    @Test func parsesECB() throws {
        let xml = """
        <gesmes:Envelope xmlns:gesmes="http://www.gesmes.org/xml/2002-08-01" xmlns="http://www.ecb.int/vocabulary/2002-08-01/eurofxref">
         <Cube><Cube time="2026-11-27"><Cube currency="USD" rate="1.25"/><Cube currency="GBP" rate="0.85"/><Cube currency="XX" rate="2"/></Cube></Cube>
        </gesmes:Envelope>
        """
        let rates = try ExchangeRates.parse(Data(xml.utf8), provider: .ecb)
        #expect(rates.keys.sorted() == ["EUR", "GBP", "USD"])
        #expect(near(rates["USD"]!, 1))
        #expect(near(rates["EUR"]!, 0.8))
        #expect(near(rates["GBP"]!, 0.68))
        #expect(throws: ExchangeRates.RatesError.self) { try ExchangeRates.parse(Data("<Cube/>".utf8), provider: .ecb) }
    }

    @Test func parsesFloatRates() throws {
        let xml = """
        <channel><item><targetCurrency>CAD</targetCurrency><exchangeRate>1.4</exchangeRate></item>
        <item><targetCurrency>EUR</targetCurrency><exchangeRate>0.9</exchangeRate></item></channel>
        """
        let rates = try ExchangeRates.parse(Data(xml.utf8), provider: .floatRates)
        #expect(rates == ["CAD": 1.4, "EUR": 0.9, "USD": 1])
    }

    @Test func mergeAndCrossRates() {
        let cached: [ExchangeRates.Provider: [String: Double]] = [.ecb: ["EUR": 0.8, "USD": 1, "RUB": 90]]
        let fetched: [ExchangeRates.Provider: [String: Double]] = [.floatRates: ["EUR": 0.9, "CAD": 1.4, "USD": 1]]
        let merged = ExchangeRates.merge(cached: cached, fetched: fetched)
        // The fresh feed claims shared currencies; RUB is dropped.
        #expect(merged[.floatRates] == ["EUR": 0.9, "CAD": 1.4, "USD": 1])
        #expect(merged[.ecb] == [:])

        let rates = ExchangeRates(fileURL: nil)
        rates.rates = merged
        #expect(rates.rate(for: "EUR") == 0.9)
        #expect(rates.rate(for: "XYZ") == nil)
        #expect(near(rates.crossRate(from: "EUR", to: "CAD")!, 1.4 / 0.9))
        #expect(rates.currencyCodes == ["CAD", "EUR", "USD"])
        #expect(rates.provider(for: "CAD") == .floatRates)
    }

    @Test func cachesToDisk() throws {
        let folder = try TemporaryFolder()
        let url = folder.url.appending(path: "rates.plist")
        let rates = ExchangeRates(fileURL: url)
        rates.rates = [.ecb: ["EUR": 0.8]]
        rates.save()
        #expect(ExchangeRates(fileURL: url).rate(for: "EUR") == 0.8)
    }
}

// MARK: - With the catalog

@Suite struct InventoryCatalogEditTests {
    @Test func consolidate() async throws {
        let (db, _) = try await Fixture.catalog.value
        var a = try lot(db, "P", "3001", color: 5, quantity: 2, price: 1)
        a.remarks = "A"
        var b = try lot(db, "P", "3001", color: 5, quantity: 6, price: 2)
        b.remarks = "B"
        let used = try lot(db, "P", "3001", color: 5, quantity: 1, condition: .used)
        let c = try lot(db, "P", "3001", color: 5, quantity: 1, price: 3)
        let other = try lot(db, "P", "3001", color: 11, quantity: 1)
        let base = BrickLink.Inventory(lots: [a, b, used, c, other])
        let order = base.lots.map(\.id)

        #expect(base.consolidationGroups(order) == [[a.id, b.id, c.id]])

        // The preview proposes the surviving lot and removes the merged ones.
        let preview = try Edit.consolidate(order, into: .first, modes: .init()).preview(on: base)
        #expect(preview.proposedLots.keys.sorted() == [a.id] && preview.proposedLots[a.id]?.quantity == 9)
        #expect(preview.removedLots == [b.id, c.id])

        var inventory = base
        let modes = BrickLink.FieldMergeModes([.price: .mergeAverage, .remarks: .mergeText])
        var result = try inventory.apply(.consolidate(order, into: .first, modes: modes))
        #expect(result.changedLots == 3)
        #expect(inventory.lots.map(\.id) == [a.id, used.id, other.id])
        #expect(inventory.lots[0].quantity == 9)
        // (1×2 + 2×6) / 8 = 1.75, then (1.75×8 + 3×1) / 9
        #expect(near(inventory.lots[0].price, (1.75 * 8 + 3) / 9))
        #expect(inventory.lots[0].remarks == "A, B")

        inventory = base
        try inventory.apply(.consolidate(order, into: .highestIndex, modes: .init(), keepEmptyLots: true))
        #expect(inventory.lots.count == 5)
        #expect(inventory.lots.map(\.quantity) == [0, 0, 1, 9, 1])

        inventory = base
        result = try inventory.apply(.consolidate(order, into: .chosen([used.id]), modes: .init()))
        #expect(result.isEmpty) // no group member chosen: skipped
    }

    @Test func addConsolidatingCopyAndSubtract() async throws {
        let (db, _) = try await Fixture.catalog.value
        let red = try lot(db, "P", "3001", color: 5, quantity: 2)
        var inventory = BrickLink.Inventory(lots: [red])

        var incoming = try lot(db, "P", "3001", color: 5, quantity: 3, price: 0.5)
        incoming.remarks = "new"
        let blue = try lot(db, "P", "3001", color: 7, quantity: 1)
        let result = try inventory.apply(.add([incoming, blue], consolidatingWith: BrickLink.FieldMergeModes(.merge)))
        #expect(result.changedLots == 2 && result.insertedLots.count == 1)
        #expect(inventory.lots.count == 2)
        #expect(inventory.lots[0].quantity == 5 && inventory.lots[0].price == 0.5 && inventory.lots[0].remarks == "new")

        var source = red.duplicated() // from another inventory
        source.remarks = "Bin 7"
        try inventory.apply(.copyFields(from: [source], modes: .init([.remarks: .copy])))
        #expect(inventory.lots[0].remarks == "Bin 7")

        // 7 red: 5 available, the rest goes negative on the last match; black isn't there at all.
        let subtract = [try lot(db, "P", "3001", color: 5, quantity: 7), try lot(db, "P", "3001", color: 11, quantity: 2)]
        let sub = try inventory.apply(.subtract(subtract))
        #expect(inventory.lots[0].quantity == -2)
        #expect(sub.insertedLots.count == 1)
        #expect(inventory.lots.last?.quantity == -2 && inventory.lots.last?.color?.id == 11)
    }

    @Test func partOut() async throws {
        let (db, _) = try await Fixture.catalog.value
        let set = try #require(db.item(typeID: "S", id: "6020-1")) // Magic Shop, has minifigs
        let traits = set.partOutTraits
        #expect(traits.contains(.minifigs))

        let plain = set.partOut(options: .init(quantity: 2))
        #expect(plain.contains { $0.item?.itemTypeID == "M" })
        #expect(plain.allSatisfy { $0.quantity > 0 && $0.quantity % 2 == 0 })
        // Equal parts are merged into one lot.
        #expect(Set(plain.map { [$0.item!.index, $0.color?.index ?? -1, $0.status == .extra ? 1 : 0] }).count == plain.count)

        let deep = set.partOut(options: .init(traits: .minifigs))
        #expect(!deep.contains { $0.item?.itemTypeID == "M" })
        #expect(deep.reduce(0) { $0 + $1.quantity } > plain.reduce(0) { $0 + $1.quantity } / 2)

        var setLot = try lot(db, "S", "6020-1", quantity: 1, condition: .used)
        setLot.status = .exclude
        let brick = try lot(db, "P", "3001", color: 5)
        var inventory = BrickLink.Inventory(lots: [setLot, brick])
        let result = try inventory.apply(.partOut([setLot.id, brick.id], options: .init()))
        #expect(result.changedLots == 1 && result.skippedLots == 1)
        #expect(inventory.lots.last?.id == brick.id)
        #expect(inventory.lots.count == plain.count + 1)
        #expect(inventory.lots.dropLast().allSatisfy { $0.status == .exclude || $0.status == .extra })
        #expect(inventory.lots.dropLast().contains { $0.condition == .used })
        #expect(result.insertedLots == inventory.lots.dropLast().map(\.id))
    }

    @Test func csvWithCatalog() async throws {
        let (db, _) = try await Fixture.catalog.value
        let brick = try #require(db.item(typeID: "P", id: "3001"))
        let pcc = try #require(brick.pccs.first)
        let found = try #require(db.partColorCode(pcc.code))
        let csv = "Part,Colour,Element,Qty,Cond\n3001,red,,4,N\n,,\(pcc.code),2,used\nnope,Red,,1,N\n"
        let (inventory, report) = BrickLink.CSVImport.inventory(from: Data(csv.utf8), catalog: db)
        #expect(inventory.lots.count == 3)
        #expect(inventory.lots[0].item == brick && inventory.lots[0].color?.id == 5 && inventory.lots[0].quantity == 4)
        #expect(inventory.lots[1].item == found.item && inventory.lots[1].color == found.color)
        #expect(inventory.lots[1].condition == .used)
        #expect(inventory.lots[2].isIncomplete)
        #expect(report.invalidLotCount == 1)
    }
}

// MARK: - Undo

@MainActor @Suite struct InventoryEditUndoTests {
    @Test func everyEditUndoesAndRedoes() async throws {
        let (db, _) = try await Fixture.catalog.value
        let folder = try TemporaryFolder()
        let url = folder.url.appending(path: "imported.bsx")
        try fixture("imported.bsx").write(to: url)
        let document = InventoryDocument(id: .library("imported.bsx"), fileURL: url)
        document.autosaveDelay = nil
        document.undoManager.groupsByEvent = false
        await document.load(catalog: db)
        #expect(document.state == .ready)

        let lots = document.inventory.lots
        let all = Set(lots.map(\.id))
        let first: Set = [lots[0].id]
        let setLot = try #require(lots.first { $0.item?.itemTypeID == "S" && $0.item?.hasInventory == true })
        let extra = try lot(db, "P", "3001", color: 5, quantity: 1)

        let edits: [Edit] = [
            .set([.quantity(77), .remarks("undo me")], lots: first),
            .setNumber(.priceDiff, 1, lots: all),
            .setText(.comments, "c", lots: all),
            .addTags(.remarks, "tag", lots: all),
            .removeTags(.remarks, "Bin", lots: all),
            .add([extra], consolidatingWith: .init(.merge)),
            .insert([extra], after: lots[1].id),
            .remove(first),
            .duplicate(all),
            .consolidate(lots.map(\.id) + lots.map(\.id), into: .first, modes: .init(.mergeAverage)),
            .copyFields(from: [extra], modes: .init([.remarks: .copy])),
            .subtract([extra]),
            .partOut([setLot.id], options: .init()),
            .adjustPrices(all, by: .percent(-10), includingTierPrices: true),
            .roundPrices(all),
            .setTierPricesRelative(all, percentOff: [5, 10, 15]),
            .adjustCosts(all, by: .fixed(1)),
            .roundCosts(all),
            .spreadCost(all, amount: 100, byWeight: true),
            .multiplyQuantities(all, by: 3),
            .divideQuantities(all, by: 1 + 0), // no-op: must not create an undo step
            .changeCurrency(to: "EUR", rate: 0.9),
            .resetDifferenceBase(),
        ]

        for edit in edits {
            let before = (document.inventory.lots, document.inventory.currencyCode, document.inventory.differenceBase)
            let undoCount = document.undoManager.canUndo
            let result = try document.apply(edit)
            if result.isEmpty {
                #expect(document.undoManager.canUndo == undoCount, "\(edit.actionName) changed nothing but registered undo")
                continue
            }
            let after = (document.inventory.lots, document.inventory.currencyCode, document.inventory.differenceBase)
            #expect(document.undoActionName == edit.actionName)
            document.undo()
            #expect(document.inventory.lots == before.0, "undo \(edit.actionName)")
            #expect(document.inventory.currencyCode == before.1 && document.inventory.differenceBase == before.2)
            document.redo()
            #expect(document.inventory.lots == after.0, "redo \(edit.actionName)")
            #expect(document.inventory.currencyCode == after.1 && document.inventory.differenceBase == after.2)
        }

        // A failing edit changes nothing and registers nothing.
        document.undoManager.removeAllActions()
        let lotsBefore = document.inventory.lots
        #expect(throws: BrickLink.InventoryEditError.self) { try document.apply(.changeCurrency(to: "EUR", rate: -1)) }
        #expect(document.inventory.lots == lotsBefore)
        #expect(!document.undoManager.canUndo)
    }

    @Test func changeCurrencyWithRates() async throws {
        let folder = try TemporaryFolder()
        let url = folder.url.appending(path: "edited.bsx")
        try fixture("edited.bsx").write(to: url)
        let document = InventoryDocument(id: .library("edited.bsx"), fileURL: url)
        document.autosaveDelay = nil
        await document.load(catalog: nil)
        let price = try #require(document.inventory.lots.first?.price)

        let rates = ExchangeRates(fileURL: nil)
        #expect(throws: BrickLink.InventoryEditError.self) { try document.changeCurrency(to: "EUR", exchangeRates: rates) }
        rates.rates = [.ecb: ["EUR": 0.5, "USD": 1]]
        #expect(document.inventory.currencyCode == "USD")
        try document.changeCurrency(to: "EUR", exchangeRates: rates)
        #expect(document.inventory.currencyCode == "EUR")
        #expect(near(document.inventory.lots[0].price, price * 0.5))
        document.undo()
        #expect(document.inventory.currencyCode == "USD")
        #expect(document.inventory.lots[0].price == price)
    }
}
