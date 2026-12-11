import Foundation
import Testing
@testable import BrickCore
@testable import BrickInventoryTools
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
        #expect(strategy.time == .recentSales && strategy.price == .quantityAverage && strategy.adjustment == 0)
        #expect(near(strategy.price(from: guide([(.recentSales, .new, sold)]), condition: .new, currencyRate: 1, currencyCode: "USD"), 0.10))
    }

    @Test func convertsAdjustsAndRounds() {
        let pg = guide([(.recentSales, .new, sold)])
        var strategy = BrickLink.PricingStrategy(price: .average, adjustment: 10)
        // 0.12 USD × 1.5 × 1.1 = 0.198
        #expect(near(strategy.price(from: pg, condition: .new, currencyRate: 1.5, currencyCode: "CAD"), 0.20))
        strategy.rounding = .exact
        #expect(near(strategy.price(from: pg, condition: .new, currencyRate: 1.5, currencyCode: "CAD"), 0.198))
        strategy.rounding = .roundNumber
        #expect(near(strategy.price(from: pg, condition: .new, currencyRate: 1.5, currencyCode: "CAD"), 0.20))
        // 0.12 USD × 150 × 1.1 = 19.8 → whole yen
        strategy.rounding = .minorUnit
        #expect(near(strategy.price(from: pg, condition: .new, currencyRate: 150, currencyCode: "JPY"), 20))
    }

    private func round(_ rounding: BrickLink.PricingStrategy.Rounding, _ value: Double, _ code: String = "USD") -> Double {
        rounding.round(value, currencyCode: code)
    }

    @Test func minorUnitFollowsTheCurrency() {
        #expect(near(round(.minorUnit, 0.1234), 0.12))
        #expect(near(round(.minorUnit, 3.6, "JPY"), 4))
        #expect(near(round(.minorUnit, 0.1234, "KWD"), 0.123))
        #expect(near(round(.exact, 0.12345), 0.123))
    }

    @Test func roundNumbersStepByMagnitude() {
        #expect(near(round(.roundNumber, 0.07), 0.07)) // step would be finer than a cent
        #expect(near(round(.roundNumber, 0.123), 0.12))
        #expect(near(round(.roundNumber, 3.47), 3.5))
        #expect(near(round(.roundNumber, 27.3), 27))
        #expect(near(round(.roundNumber, 63), 65))
        #expect(near(round(.roundNumber, 1000), 1000)) // an exact power of ten is its own decade
        #expect(near(round(.roundNumber, 1234, "JPY"), 1200))
    }

    @Test func endingInNine() {
        #expect(near(round(.endingInNine, 3.47), 3.49))
        #expect(near(round(.endingInNine, 7.3), 7.49))
        #expect(near(round(.endingInNine, 1.0), 0.99))
        #expect(near(round(.endingInNine, 63), 64.99))
        #expect(near(round(.endingInNine, 63, "JPY"), 59))
        #expect(near(round(.endingInNine, 0.07), 0.07)) // 0.09 is more than 10% off
    }

    @Test func endingInFiveOrZero() {
        #expect(near(round(.endingInFiveOrZero, 0.27), 0.25))
        #expect(near(round(.endingInFiveOrZero, 3.8), 4.0))
        #expect(near(round(.endingInFiveOrZero, 27), 25))
        #expect(near(round(.endingInFiveOrZero, 1252), 1250))
    }

    @Test func endingInFourOrNine() {
        #expect(near(round(.endingInFourOrNine, 0.26), 0.24))
        #expect(near(round(.endingInFourOrNine, 3.8), 3.9))
        #expect(near(round(.endingInFourOrNine, 27), 29))
        #expect(near(round(.endingInFourOrNine, 1250), 1240))
        #expect(near(round(.endingInFourOrNine, 0.02), 0.02)) // 0.04 is more than 10% off
    }

    @Test func roundingNeverReachesZero() {
        #expect(near(round(.minorUnit, 0.002), 0.01))
        #expect(near(round(.roundNumber, 0.004), 0.01))
        #expect(near(round(.exact, 0.0001), 0.001))
        #expect(round(.minorUnit, 0) == 0)
        #expect(round(.minorUnit, .nan) == 0)
    }

    @Test func minimumPrice() {
        let pg = guide([(.recentSales, .new, sold)])
        var strategy = BrickLink.PricingStrategy(price: .lowest, minimumPrice: 0.07)
        #expect(near(strategy.price(from: pg, condition: .new, currencyRate: 1, currencyCode: "USD"), 0.07))
        strategy.price = .highest
        #expect(near(strategy.price(from: pg, condition: .new, currencyRate: 1, currencyCode: "USD"), 0.30))
    }

    @Test func fallsBackToOtherPeriodThenNothing() {
        let strategy = BrickLink.PricingStrategy()
        let onlyForSale = guide([(.current, .used, forSale)])
        #expect(near(strategy.price(from: onlyForSale, condition: .used, currencyRate: 1, currencyCode: "USD"), 0.17))
        #expect(strategy.price(from: onlyForSale, condition: .new, currencyRate: 1, currencyCode: "USD") == nil)
        #expect(strategy.price(from: nil, condition: .new, currencyRate: 1, currencyCode: "USD") == nil)
        #expect(strategy.price(from: guide([(.recentSales, .new, sold)]), condition: .new, currencyRate: 0, currencyCode: "USD") == nil)
    }

    @Test func codableRoundTrip() throws {
        let strategy = BrickLink.PricingStrategy(time: .current, price: .lowest, adjustment: -5, rounding: .endingInNine, minimumPrice: 0.02)
        let data = try JSONEncoder().encode(strategy)
        #expect(try JSONDecoder().decode(BrickLink.PricingStrategy.self, from: data) == strategy)
    }
}

@Suite struct SuggestedPricesTests {
    @Test func appliesToLotsWithCachedGuides() async throws {
        let (db, _) = try await Fixture.catalog.value
        let brick = try #require(db.item(typeID: "P", id: "3001"))
        func lot(color: UInt32, price: Double, comments: String = "") throws -> BrickLink.Lot {
            var lot = BrickLink.Lot(item: brick, color: db.color(id: color)!)
            lot.price = price
            lot.comments = comments
            return lot
        }
        let cheap = try lot(color: 5, price: 0.02)
        let commented = try lot(color: 5, price: 0.5, comments: "Slightly scratched")
        let noGuide = try lot(color: 11, price: 0.5)
        let key = try #require(cheap.priceGuideKey())
        let pg = guide([(.recentSales, .new, sold)])
        let guides = [key: BrickLink.PriceGuide(key: key, data: pg.data, lastUpdated: .now)]

        var inventory = BrickLink.Inventory(lots: [cheap, commented, noGuide])
        let prices = BrickLink.PricingStrategy().suggestedPrices(for: inventory.lots, guides: guides, currencyRate: 1, currencyCode: "USD")
        #expect(prices.keys.contains(commented.id))
        let skipping = BrickLink.PricingStrategy(excludesCommentedLots: true)
            .suggestedPrices(for: inventory.lots, guides: guides, currencyRate: 1, currencyCode: "USD")
        #expect(Set(skipping.keys) == [cheap.id])
        let result = try inventory.apply(.assign(field: .price, values: BrickLink.LotNumbers(prices)))
        #expect(result.changedLots == 2) // the lot without a price guide isn't in `prices`
        #expect(inventory.lots.map(\.price) == [0.10, 0.10, 0.5])
    }
}
