import Foundation
import Synchronization
import Testing
@testable import BrickCore
@testable import BrickInventoryTools
@testable import BrickStoreKit

/// Hits BrickLink for real. Opt in with `BRICKSTORE_LIVE_TESTS=1`.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["BRICKSTORE_LIVE_TESTS"] == "1"))
struct LiveTests {
    @Test func picture() async throws {
        let cache = BrickLink.PictureCache(directory: nil)
        let pic = try await cache.picture(for: .init(itemTypeID: "P", itemID: "3001", colorID: 5))
        #expect(pic.exists)
        #expect(pic.makeImage() != nil)
        print("3001 in red: \(pic.data?.count ?? 0) bytes, \(pic.pixelSize ?? .zero)")
    }

    @Test func priceGuideBatch() async throws {
        let (_, url) = try await Fixture.catalog.value
        let key = try #require(BrickStoreCatalogSource.apiKeys(forCatalogAt: url)["affiliate"])
        let cache = BrickLink.PriceGuideCache(provider: AffiliatePriceGuideProvider(apiKey: key), directory: nil)
        let keys: [BrickLink.PriceGuide.Key] = [
            .init(itemTypeID: "P", itemID: "3001", colorID: 5),
            .init(itemTypeID: "P", itemID: "3001", colorID: 11),
            .init(itemTypeID: "S", itemID: "10179-1", colorID: 0),
        ]
        let pgs = await cache.priceGuides(for: keys)
        #expect(pgs.count == keys.count)
        for key in keys {
            let pg = try #require(pgs[key])
            for time in BrickLink.PriceGuide.Time.allCases {
                for cond in BrickLink.Condition.allCases {
                    let s = pg[time, cond]
                    print("\(key) \(time) \(cond): lots \(s.lots) qty \(s.quantity) min \(s.lowest) avg \(s.average) qavg \(s.quantityAverage) max \(s.highest)")
                }
            }
            #expect(!pg.data.isEmpty)
        }
    }
}

/// Reads the real account (read-only). Opt in with `BRICKLINK_ACCESS_TOKEN=<token>`; set
/// `BRICKLINK_RECORD_DIR` to also write every response there, to refresh `Fixtures/Account` (scrub them first).
@Suite(.enabled(if: ProcessInfo.processInfo.environment["BRICKLINK_ACCESS_TOKEN"] != nil))
@MainActor struct LiveAccountTests {
    nonisolated static func recorder(_ dir: URL) -> BrickLink.AccountClient.Recorder {
        let counter = Mutex(0)
        return { request, response, data in
            let n = counter.withLock { $0 += 1; return $0 }
            let name = String(format: "%02d-%d-", n, response.statusCode) + (request.url?.lastPathComponent ?? "response")
            try? data.write(to: dir.appending(path: name))
        }
    }

    @Test func readEverything() async throws {
        let env = ProcessInfo.processInfo.environment
        let recordDir = env["BRICKLINK_RECORD_DIR"].map { URL(filePath: $0) }
        let client = BrickLink.AccountClient(recorder: recordDir.map(Self.recorder))
        let account = BrickLinkAccount(service: client, credentials: BrickLink.InMemoryCredentialStore(), orderCacheURL: nil)
        let (db, _) = try await Fixture.catalog.value
        account.catalog = { db }
        try await account.signIn(["accessToken": try #require(env["BRICKLINK_ACCESS_TOKEN"])])
        #expect(account.isAuthenticated)

        let store = try await account.updateStore()
        print("Store: \(store.lots.count) lots in \(store.currencyCode), \(store.report.invalidLotCount) unresolved")
        let orders = try await account.updateOrders(.lastDays(90))
        print("Orders (90 days): \(orders.count)")
        if let order = orders.first {
            let (inventory, _) = try await account.inventory(for: order)
            let withAddress = try await account.fetchAddress(for: order)
            print("Order \(order.id): \(inventory.lots.count) lots, address \(withAddress.address?.count ?? 0) chars")
        }
        let carts = try await account.updateCarts()
        print("Carts: \(carts.count)")
        if let cart = carts.first { print("Cart \(cart.storeName): \(try await account.inventory(for: cart).inventory.lots.count) lots") }
        let lists = try await account.updateWantedLists()
        print("Wanted lists: \(lists.count)")
        if let list = lists.first { print("Wanted list \(list.name): \(try await account.inventory(for: list).inventory.lots.count) lots") }
    }
}
