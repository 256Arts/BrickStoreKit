import Foundation

extension BrickLink.Order {
    /// What the seller does next with a received order.
    public enum Step: Int, CaseIterable, Comparable, Sendable {
        /// Paid, not all lots picked yet.
        case pick
        /// Paid and picked here, or packed on BrickLink.
        case ship
        /// Pending, Updated or Processing: the seller still has to acknowledge the order, add shipping and send the invoice.
        case invoice
        /// Ready: the invoice is sent and the buyer hasn't paid yet (lots can be picked already).
        case awaitPayment

        public static func < (a: Step, b: Step) -> Bool { a.rawValue < b.rawValue }
    }

    /// The next step of a received order; `nil` for placed orders and ones that need nothing more
    /// (shipped, completed, cancelled, in dispute).
    /// - Parameter isPicked: Every lot has been picked (`PickProgress.isComplete`).
    public func step(isPicked: Bool) -> Step? {
        guard kind == .received else { return nil }
        switch status {
        case .paid: return isPicked ? .ship : .pick
        case .packed: return .ship
        case .pending, .updated, .processing: return .invoice
        case .ready: return .awaitPayment
        default: return nil
        }
    }
}

extension Workspace {
    /// The next step of an order, with its pick progress.
    public func step(for order: BrickLink.Order) -> BrickLink.Order.Step? {
        order.step(isPicked: pickProgress.isComplete(order.id))
    }

    /// Received orders that still need something, grouped by next step (to pick, to ship, waiting for
    /// payment), oldest first within each.
    public func fulfillmentQueue() -> [(step: BrickLink.Order.Step, orders: [BrickLink.Order])] {
        let grouped = Dictionary(grouping: account.orders(kind: .received)) { step(for: $0) }
        return BrickLink.Order.Step.allCases.compactMap { step in
            guard let orders = grouped[step], !orders.isEmpty else { return nil }
            return (step, orders.sorted { ($0.date, $0.id) < ($1.date, $1.id) })
        }
    }

    /// Orders the seller can act on now (to pick, ship or invoice): the sidebar's and app icon's badge.
    public var actionableOrderCount: Int {
        account.orders(kind: .received).count { step(for: $0).map { $0 != .awaitPayment } ?? false }
    }

    /// How many days back an order refresh has to go to cover every order still in the queue (and at
    /// least `minimumDays`), so their statuses don't go stale.
    public func fulfillmentRefreshDays(minimumDays: Int, today: Date = .now) -> Int {
        let oldest = fulfillmentQueue().flatMap(\.orders).map(\.date).min()
        let calendar = Calendar(identifier: .gregorian)
        let age = oldest.map { calendar.dateComponents([.day], from: $0.date(), to: today).day ?? 0 } ?? 0
        return min(max(minimumDays, age + 1), 365)
    }
}

extension BrickLinkAccount {
    /// Downloads the orders of the last `days` days and returns the received orders that weren't known
    /// before — none when there was nothing cached yet, so a first download doesn't announce the
    /// account's whole history.
    public func updateOrdersReportingNew(lastDays days: Int) async throws -> [BrickLink.Order] {
        let known = orders.value.map { Set($0.map(\.id)) }
        let updated = try await updateOrders(.lastDays(days))
        guard let known else { return [] }
        return updated.filter { $0.kind == .received && !known.contains($0.id) }
    }
}
