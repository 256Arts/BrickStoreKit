import Foundation
import Testing
@testable import BrickCore
@testable import BrickInventoryTools
@testable import BrickStoreKit

@MainActor @Suite struct FulfillmentTests {
    func makeDefaults() -> UserDefaults {
        UserDefaults(suiteName: "BrickStoreKitTests-\(UUID().uuidString)")!
    }

    @Test func pickProgressPersistsAndCompletes() {
        let defaults = makeDefaults()
        let progress = PickProgress(store: DefaultsPickProgressStore(defaults: defaults))
        progress.toggle(0, in: "1", lotCount: 2)
        #expect(progress.picked(in: "1") == [0] && !progress.isComplete("1"))
        progress.toggle(1, in: "1", lotCount: 2)
        #expect(progress.isComplete("1"))

        // Another launch (or device) reads the same entries.
        let relaunched = PickProgress(store: DefaultsPickProgressStore(defaults: defaults))
        #expect(relaunched.picked(in: "1") == [0, 1] && relaunched.isComplete("1"))

        relaunched.toggle(1, in: "1", lotCount: 2)
        #expect(relaunched.picked(in: "1") == [0])
        relaunched.reset("1")
        #expect(PickProgress(store: DefaultsPickProgressStore(defaults: defaults)).entry(for: "1") == nil)
    }

    @Test func oldEntriesArePruned() throws {
        let defaults = makeDefaults()
        let old = PickProgress.Entry(picked: [0], lotCount: 1, updated: .now.addingTimeInterval(-PickProgress.retention - 60))
        defaults.set(try JSONEncoder().encode(old), forKey: "pick.9")
        let progress = PickProgress(store: DefaultsPickProgressStore(defaults: defaults))
        #expect(progress.entry(for: "9") == nil && defaults.data(forKey: "pick.9") == nil)
    }

    @Test func steps() {
        var order = BrickLink.Order(id: "1", kind: .received, date: .init(year: 2026, month: 11, day: 1))
        order.status = .paid
        #expect(order.step(isPicked: false) == .pick)
        #expect(order.step(isPicked: true) == .ship)
        order.status = .packed
        #expect(order.step(isPicked: false) == .ship)
        for status in [BrickLink.Order.Status.pending, .updated, .processing] {
            order.status = status
            #expect(order.step(isPicked: true) == .invoice)
        }
        order.status = .ready
        #expect(order.step(isPicked: true) == .awaitPayment)
        order.status = .shipped
        #expect(order.step(isPicked: false) == nil)
        order.kind = .placed
        order.status = .paid
        #expect(order.step(isPicked: false) == nil)
    }

    @Test func queueFromDemoAccount() async throws {
        let folder = try TemporaryFolder()
        let workspace = makeOfflineWorkspace(folder)
        let account = workspace.account
        // Downloads wait for the catalog to load (here: to fail, it can't be downloaded).
        workspace.catalog.start()
        try await account.signIn(["accessToken": BrickLink.AccountClient.demoAccessToken])

        // Nothing cached yet: the first download announces nothing.
        #expect(try await account.updateOrdersReportingNew(lastDays: 60).isEmpty)

        var queue = workspace.fulfillmentQueue()
        #expect(queue.map(\.step) == [.pick, .ship, .invoice])
        #expect(queue.first?.orders.map(\.id) == ["31800391"])
        #expect(workspace.actionableOrderCount == 3)

        // Picking every lot moves the order to To Ship.
        let paid = try #require(queue.first?.orders.first)
        workspace.pickProgress.setPicked(Set(0 ..< paid.lotCount), in: paid.id, lotCount: paid.lotCount)
        queue = workspace.fulfillmentQueue()
        #expect(queue.map(\.step) == [.ship, .invoice])
        #expect(queue.first?.orders.map(\.id) == ["31800212", "31800391"]) // oldest first
        #expect(workspace.fulfillmentRefreshDays(minimumDays: 1) == 4)
    }
}
