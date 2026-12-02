import Foundation
import Testing
@testable import BrickStoreKit

private func near(_ a: Double?, _ b: Double) -> Bool { a.map { abs($0 - b) < 1e-9 } ?? false }

private func guide(_ cells: [(BrickLink.PriceGuide.Time, BrickLink.Condition, BrickLink.PriceGuide.Stats)]) -> BrickLink.PriceGuide {
    var data = BrickLink.PriceGuide.Data()
    for (time, condition, stats) in cells { data[time, condition] = stats }
    return BrickLink.PriceGuide(key: .init(itemTypeID: "P", itemID: "3001", colorID: 5), data: data, lastUpdated: .now)
}

private let sold = BrickLink.PriceGuide.Stats(lots: 4, quantity: 20, lowest: 0.05, average: 0.12, quantityAverage: 0.1034, highest: 0.3)
private let forSale = BrickLink.PriceGuide.Stats(lots: 9, quantity: 90, lowest: 0.08, average: 0.2, quantityAverage: 0.17, highest: 0.5)

@Suite struct PricingStrategyTests {
    @Test func defaultIsSixMonthQuantityAverageRoundedToCents() {
        let strategy = BrickLink.PricingStrategy()
        #expect(strategy.time == .pastSix && strategy.price == .quantityAverage && strategy.adjustment == 0)
        #expect(near(strategy.price(from: guide([(.pastSix, .new, sold)]), condition: .new, currencyRate: 1), 0.10))
    }

    @Test func convertsAdjustsAndRounds() {
        let pg = guide([(.pastSix, .new, sold)])
        var strategy = BrickLink.PricingStrategy(price: .average, adjustment: 10)
        // 0.12 USD × 1.5 × 1.1 = 0.198
        #expect(near(strategy.price(from: pg, condition: .new, currencyRate: 1.5), 0.20))
        strategy.rounding = .tenthOfCent
        #expect(near(strategy.price(from: pg, condition: .new, currencyRate: 1.5), 0.198))
        strategy.rounding = .fiveCents
        #expect(near(strategy.price(from: pg, condition: .new, currencyRate: 1.5), 0.20))
        strategy.adjustment = -50 // 0.09 → nearest 0.05 is 0.10
        #expect(near(strategy.price(from: pg, condition: .new, currencyRate: 1.5), 0.10))
        strategy.rounding = .tenCents
        strategy.adjustment = 0 // 0.18
        #expect(near(strategy.price(from: pg, condition: .new, currencyRate: 1.5), 0.20))
    }

    @Test func roundingNeverReachesZero() {
        #expect(near(BrickLink.PricingStrategy.Rounding.cent.round(0.002), 0.01))
        #expect(near(BrickLink.PricingStrategy.Rounding.fiveCents.round(0.149), 0.15))
        #expect(BrickLink.PricingStrategy.Rounding.cent.round(0) == 0)
        #expect(BrickLink.PricingStrategy.Rounding.cent.round(.nan) == 0)
    }

    @Test func minimumPrice() {
        let pg = guide([(.pastSix, .new, sold)])
        var strategy = BrickLink.PricingStrategy(price: .lowest, minimumPrice: 0.07)
        #expect(near(strategy.price(from: pg, condition: .new, currencyRate: 1), 0.07))
        strategy.price = .highest
        #expect(near(strategy.price(from: pg, condition: .new, currencyRate: 1), 0.30))
    }

    @Test func fallsBackToOtherPeriodThenNothing() {
        let strategy = BrickLink.PricingStrategy()
        let onlyForSale = guide([(.current, .used, forSale)])
        #expect(near(strategy.price(from: onlyForSale, condition: .used, currencyRate: 1), 0.17))
        #expect(strategy.price(from: onlyForSale, condition: .new, currencyRate: 1) == nil)
        #expect(strategy.price(from: nil, condition: .new, currencyRate: 1) == nil)
        #expect(strategy.price(from: guide([(.pastSix, .new, sold)]), condition: .new, currencyRate: 0) == nil)
    }

    @Test func codableRoundTrip() throws {
        let strategy = BrickLink.PricingStrategy(time: .current, price: .lowest, adjustment: -5, rounding: .fiveCents, minimumPrice: 0.02)
        let data = try JSONEncoder().encode(strategy)
        #expect(try JSONDecoder().decode(BrickLink.PricingStrategy.self, from: data) == strategy)
    }
}

@Suite struct MarketCheckTests {
    @Test func thresholdIsExclusive() {
        let check = { (price: Double) in BrickLink.MarketCheck.deviation(price: price, suggested: 0.10, threshold: 25) }
        #expect(check(0.10) == nil)
        #expect(check(0.075) == nil) // exactly 25% below
        #expect(check(0.125) == nil) // exactly 25% above
        #expect(check(0.074) == .belowMarket)
        #expect(check(0.126) == .aboveMarket)
        #expect(check(0) == .noPrice)
    }

    @Test func withoutSuggestionOnlyMissingPricesAreFlagged() {
        #expect(BrickLink.MarketCheck.deviation(price: 5, suggested: nil, threshold: 10) == nil)
        #expect(BrickLink.MarketCheck.deviation(price: 0, suggested: nil, threshold: 10) == .noPrice)
    }

    @Test func checksLotsAgainstCachedGuides() async throws {
        let (db, _) = try await Fixture.database.value
        let brick = try #require(db.item(typeID: "P", id: "3001"))
        func lot(color: UInt32, price: Double, condition: BrickLink.Condition = .new, status: BrickLink.Status = .include) throws -> BrickLink.Lot {
            var lot = BrickLink.Lot(item: brick, color: try #require(db.color(id: color)))
            lot.price = price
            lot.condition = condition
            lot.status = status
            return lot
        }
        let fair = try lot(color: 5, price: 0.11)
        let cheap = try lot(color: 5, price: 0.02)
        let pricey = try lot(color: 5, price: 1)
        let unpriced = try lot(color: 5, price: 0)
        let excluded = try lot(color: 5, price: 0, status: .exclude)
        let noGuide = try lot(color: 11, price: 0.5)
        let key = try #require(fair.priceGuideKey())
        let pg = guide([(.pastSix, .new, sold)])
        let guides = [key: BrickLink.PriceGuide(key: key, data: pg.data, lastUpdated: .now)]

        let check = BrickLink.MarketCheck(lots: [fair, cheap, pricey, unpriced, excluded, noGuide], guides: guides,
                                          strategy: .init(), currencyRate: 1, threshold: 25)
        #expect(check.flags == [cheap.id: .belowMarket, pricey.id: .aboveMarket, unpriced.id: .noPrice])
        #expect(check.count(.belowMarket) == 1 && check.flaggedLots.count == 3)
        #expect(near(check.suggestedPrices[fair.id], 0.10))
        #expect(check.suggestedPrices[noGuide.id] == nil && check.uncheckedLots == 1)

        var inventory = BrickLink.Inventory(lots: [fair, cheap, noGuide])
        let prices = BrickLink.PricingStrategy().suggestedPrices(for: inventory.lots, guides: guides, currencyRate: 1)
        let result = try inventory.apply(.applySuggestedPrices(Set(inventory.lots.map(\.id)), prices: prices))
        #expect(result.changedLots == 2 && result.skippedLots == 1)
        #expect(inventory.lots.map(\.price) == [0.10, 0.10, 0.5])
    }
}
