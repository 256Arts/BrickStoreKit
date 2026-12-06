import Foundation
import Testing
@testable import BrickStoreKit

private func lot(_ type: Character, _ id: String, name: String, quantity: Int = 1, price: Double,
                 sale: Int = 0, condition: BrickLink.Condition = .used, status: BrickLink.Status = .include) -> BrickLink.Lot {
    var lot = BrickLink.Lot()
    var incomplete = BrickLink.Incomplete()
    incomplete.itemTypeID = type
    incomplete.itemID = id
    incomplete.itemName = name
    lot.incomplete = incomplete
    lot.quantity = quantity
    lot.price = price
    lot.sale = sale
    lot.condition = condition
    lot.status = status
    return lot
}

@Suite struct MarketplaceListingTests {
    typealias Listing = BrickLink.MarketplaceListing

    @Test func setsAreEachTheirOwnListingAndMinifiguresShareOne() {
        let lots = [
            lot("M", "sw0001a", name: "Luke Skywalker", price: 4.4),
            lot("S", "75192-1", name: "Millennium Falcon", price: 812.5, condition: .new),
            lot("P", "3001", name: "Brick 2 x 4", price: 0.1),
            lot("M", "sw0002", name: "Han Solo", quantity: 2, price: 9.5),
            lot("M", "sw0003", name: "Excluded", price: 3, status: .exclude),
            lot("S", "10179-1", name: "Out of stock", quantity: 0, price: 500),
        ]
        let listings = Listing.listings(for: lots, options: .init(currencyCode: "USD", locale: Locale(identifier: "en_US")))
        #expect(listings.map(\.kind) == [.set, .minifigures])
        #expect(listings[0].title == "LEGO 75192 Millennium Falcon")
        #expect(listings[0].price == 813)
        #expect(listings[1].entries.map(\.number) == [1, 2])
        #expect(listings[1].entries.map(\.price) == [4, 10])
    }

    @Test func pricesAreAdjustedAfterSaleAndWhole() {
        let options = Listing.Options(adjustment: -10, currencyCode: "USD", locale: Locale(identifier: "en_US"))
        #expect(options.listingPrice(for: lot("M", "a", name: "", price: 20, sale: 50).sellingPrice) == 9)
        #expect(options.listingPrice(for: 0.2) == 1)
    }

    @Test func descriptionListsTiersAndPrices() {
        let options = Listing.Options(tiers: [.init(quantity: 15, percent: 20), .init(quantity: 5, percent: 10), .init(quantity: 3, percent: 0)],
                                      currencyCode: "USD", locale: Locale(identifier: "en_US"))
        let listing = Listing.listings(for: [lot("M", "sw0001a", name: "Luke", price: 4), lot("M", "sw0002", name: "Han", quantity: 2, price: 12)],
                                       options: options)[0]
        #expect(listing.title == "LEGO Minifigures ($4–$12 each)")
        #expect(listing.tiersText == "Buy 5, get 10% off · Buy 15, get 20% off")
        let text = listing.description
        #expect(text.contains("• Buy 5, get 10% off\n• Buy 15, get 20% off"))
        #expect(text.contains("1. Luke (sw0001a) – $4"))
        #expect(text.contains("2. Han (sw0002) – $12 (2 available)"))
        #expect(text.contains("All used."))
    }

    @Test func imagesHoldAtMostTwentyEvenly() {
        let lots = (0 ..< 45).map { lot("M", "f\($0)", name: "Fig", price: 1) }
        let listing = Listing.listings(for: lots, options: .init())[0]
        #expect(listing.imagePages.map(\.count) == [15, 15, 15])
        #expect(Listing.grid(for: 20) == (5, 4))
        #expect(Listing.grid(for: 15) == (4, 4))
        #expect(Listing.grid(for: 1) == (1, 1))
    }

    @Test func tiersRoundTripThroughAppStorage() {
        let tiers = BrickLink.DiscountTiers.default
        #expect(BrickLink.DiscountTiers(rawValue: tiers.rawValue) == tiers)
    }
}
