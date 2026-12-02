import Foundation
import Observation

/// The user's BrickLink account: sign-in state, store inventory, orders, carts and wanted lists.
///
/// Signing in takes a BrickStore access token (see `BrickLink.WebPage.accessManagement`), kept in the
/// iCloud Keychain. Downloads are single-flight per kind: asking again while one runs joins it.
/// Orders are cached on disk and merged across downloads, like the desktop app's order database.
@MainActor @Observable
public final class BrickLinkAccount {
    public enum UpdateStatus: Equatable, Sendable {
        case idle
        case updating
        case failed(String)
    }

    /// Something downloaded from the account, with when and how the last download went.
    public struct Remote<Value: Sendable>: Sendable {
        public internal(set) var value: Value?
        public internal(set) var lastUpdated: Date?
        public internal(set) var status = UpdateStatus.idle
        public var isUpdating: Bool { status == .updating }
    }

    public private(set) var hasAccessToken = false
    /// Signed in to the built-in demo account (`AccountClient.demoAccessToken`), which never goes online.
    public private(set) var isDemo = false
    /// BrickLink accepted the token in this session.
    public private(set) var isAuthenticated = false
    public private(set) var isSigningIn = false
    /// Why the last sign-in failed (cleared by the next success).
    public private(set) var authenticationError: String?

    public private(set) var store = Remote<BrickLink.XMLImport>()
    /// Newest first. Loaded from the on-disk cache at `start()`.
    public private(set) var orders = Remote<[BrickLink.Order]>()
    public private(set) var carts = Remote<[BrickLink.Cart]>()
    public private(set) var wantedLists = Remote<[BrickLink.WantedList]>()

    /// The catalog to resolve downloaded lots against (the workspace's, once loaded).
    @ObservationIgnored public var database: @MainActor () async -> BrickLink.Database? = { nil }

    @ObservationIgnored public let client: BrickLink.AccountClient
    @ObservationIgnored private let credentials: any BrickLink.CredentialStore
    @ObservationIgnored private let orderCacheURL: URL?
    @ObservationIgnored private var tasks: [AnyKeyPath: Task<any Sendable, any Error>] = [:]
    @ObservationIgnored private var started = false
    @ObservationIgnored private var saveTask: Task<Void, Never>?

    /// `Caches/BrickStoreKit/orders.plist`.
    public nonisolated static var defaultOrderCacheURL: URL {
        URL.cachesDirectory.appending(path: "BrickStoreKit/orders.plist")
    }

    public init(credentials: any BrickLink.CredentialStore = BrickLink.KeychainCredentialStore(),
                client: BrickLink.AccountClient = BrickLink.AccountClient(),
                orderCacheURL: URL? = BrickLinkAccount.defaultOrderCacheURL) {
        self.credentials = credentials
        self.client = client
        self.orderCacheURL = orderCacheURL
    }

    /// Reads the stored token and the order cache. Doesn't touch the network.
    public func start() async {
        guard !started else { return }
        started = true
        let token = try? credentials.accessToken()
        await client.setAccessToken(token)
        hasAccessToken = token != nil
        isDemo = BrickLink.AccountClient.isDemo(accessToken: token)
        if let orderCacheURL, let cached = await Self.loadOrders(from: orderCacheURL) {
            orders.value = cached.orders
            orders.lastUpdated = cached.updated
        }
    }

    // MARK: Signing in

    /// Checks `accessToken` with BrickLink and stores it. A token BrickLink rejects is not stored; one
    /// that can't be checked right now (offline) is, so it works later.
    public func signIn(accessToken: String) async throws {
        let token = accessToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard BrickLink.AccountClient.isWellFormed(accessToken: token) else { throw BrickLink.AccountError.malformedAccessToken }
        await start()
        isSigningIn = true
        defer { isSigningIn = false }
        await client.setAccessToken(token)
        do {
            try await client.authenticate()
            authenticationError = nil
        } catch let error as BrickLink.AccountError {
            if case .authenticationFailed = error {
                await client.setAccessToken(try? credentials.accessToken())
                await syncAuthentication(error)
                throw error
            }
        } catch {
            // Offline or similar: keep the token.
        }
        try credentials.setAccessToken(token)
        hasAccessToken = true
        isDemo = BrickLink.AccountClient.isDemo(accessToken: token)
        await syncAuthentication(nil)
    }

    /// Forgets the token and everything downloaded with it (including the order cache).
    public func signOut() async throws {
        for task in tasks.values { task.cancel() }
        tasks = [:]
        try credentials.setAccessToken(nil)
        await client.setAccessToken(nil)
        hasAccessToken = false
        isAuthenticated = false
        isDemo = false
        authenticationError = nil
        store = .init()
        orders = .init()
        carts = .init()
        wantedLists = .init()
        await saveTask?.value
        if let orderCacheURL { try? FileManager.default.removeItem(at: orderCacheURL) }
    }

    // MARK: Downloads

    /// Downloads the store inventory (`Store`).
    @discardableResult
    public func updateStore() async throws -> BrickLink.XMLImport {
        try await update(\.store) { client, database in try await client.storeInventory(database: database) }
    }

    /// Downloads the orders matching `query` and merges them into `orders` (`Orders::startUpdate`).
    @discardableResult
    public func updateOrders(_ query: BrickLink.OrderQuery = .lastDays(60)) async throws -> [BrickLink.Order] {
        try await update(\.orders) { [orders] client, database in
            let fetched = try await client.orders(query, database: database)
            return Self.merge(fetched, into: orders.value ?? [])
        }
    }

    /// Downloads the list of shopping carts (`Carts`).
    @discardableResult
    public func updateCarts() async throws -> [BrickLink.Cart] {
        try await update(\.carts) { client, _ in try await client.carts() }
    }

    /// Downloads the list of wanted lists (`WantedLists`).
    @discardableResult
    public func updateWantedLists() async throws -> [BrickLink.WantedList] {
        try await update(\.wantedLists) { client, _ in try await client.wantedLists() }
    }

    /// Cached orders, filtered (`nil` = any).
    public func orders(kind: BrickLink.Order.Kind? = nil, status: Set<BrickLink.Order.Status>? = nil,
                       from: BrickLink.Day? = nil, to: BrickLink.Day? = nil) -> [BrickLink.Order] {
        (orders.value ?? []).filter { order in
            (kind == nil || order.kind == kind)
                && (status?.contains(order.status) ?? true)
                && (from.map { order.date >= $0 } ?? true)
                && (to.map { order.date <= $0 } ?? true)
        }
    }

    // MARK: Inventories

    /// The store inventory as a new inventory (downloading it if there's none yet).
    public func storeInventory() async throws -> BrickLink.XMLImport {
        if let value = store.value { return value }
        return try await updateStore()
    }

    /// An order's lots (from the cache, no download).
    public func inventory(for order: BrickLink.Order) async throws -> (inventory: BrickLink.Inventory, report: BrickLink.ParseReport) {
        let database = await database()
        return try order.inventory(database: database)
    }

    public func inventory(for cart: BrickLink.Cart) async throws -> (inventory: BrickLink.Inventory, report: BrickLink.ParseReport) {
        try await authenticated { client, database in try await client.inventory(for: cart, database: database) }
    }

    public func inventory(for wantedList: BrickLink.WantedList) async throws -> (inventory: BrickLink.Inventory, report: BrickLink.ParseReport) {
        try await authenticated { client, database in try await client.inventory(for: wantedList, database: database) }
    }

    /// Fetches the other party's address and phone for an order and caches them. Done on demand,
    /// not for every order like the desktop app (one page load per order).
    @discardableResult
    public func fetchAddress(for order: BrickLink.Order) async throws -> BrickLink.Order {
        let result = try await authenticated { client, _ in try await client.addressAndPhone(for: order) }
        var updated = order
        updated.address = result?.address ?? String(localized: "Address not available")
        updated.phone = result?.phone ?? ""
        if var list = orders.value, let index = list.firstIndex(where: { $0.id == order.id }) {
            list[index].address = updated.address
            list[index].phone = updated.phone
            orders.value = list
            saveOrders()
        }
        return updated
    }

    // MARK: Plumbing

    private func authenticated<V: Sendable>(_ work: @escaping @Sendable (BrickLink.AccountClient, BrickLink.Database?) async throws -> V) async throws -> V {
        await start()
        let database = await database()
        do {
            let value = try await work(client, database)
            await syncAuthentication(nil)
            return value
        } catch {
            await syncAuthentication(error)
            throw error
        }
    }

    private func update<V: Sendable>(_ keyPath: ReferenceWritableKeyPath<BrickLinkAccount, Remote<V>>,
                                     _ fetch: @escaping @Sendable (BrickLink.AccountClient, BrickLink.Database?) async throws -> V) async throws -> V {
        if let running = tasks[keyPath] { return try await running.value as! V }
        self[keyPath: keyPath].status = .updating
        let task = Task<any Sendable, any Error> { try await self.authenticated(fetch) }
        tasks[keyPath] = task
        defer { if tasks[keyPath] == task { tasks[keyPath] = nil } }
        do {
            let value = try await task.value as! V
            guard !task.isCancelled else { throw CancellationError() }
            self[keyPath: keyPath].value = value
            self[keyPath: keyPath].lastUpdated = .now
            self[keyPath: keyPath].status = .idle
            if keyPath == \BrickLinkAccount.orders { saveOrders() }
            return value
        } catch {
            if !task.isCancelled { self[keyPath: keyPath].status = .failed(error.localizedDescription) }
            throw error
        }
    }

    private func syncAuthentication(_ error: (any Error)?) async {
        isAuthenticated = await client.isAuthenticated
        if let error = error as? BrickLink.AccountError {
            switch error {
            case .authenticationFailed, .notSignedIn: authenticationError = error.localizedDescription
            default: break
            }
        } else if error == nil, isAuthenticated {
            authenticationError = nil
        }
    }

    /// New downloads replace cached orders with the same id (keeping a fetched address); newest first.
    nonisolated static func merge(_ fetched: [BrickLink.Order], into cached: [BrickLink.Order]) -> [BrickLink.Order] {
        var byID = Dictionary(cached.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for var order in fetched {
            if order.address == nil, let old = byID[order.id] {
                order.address = old.address
                order.phone = old.phone
            }
            byID[order.id] = order
        }
        return byID.values.sorted { ($0.date, $0.id) > ($1.date, $1.id) }
    }

    private struct OrderCache: Codable {
        var updated: Date?
        var orders: [BrickLink.Order]
    }

    private func saveOrders() {
        guard let orderCacheURL else { return }
        let cache = OrderCache(updated: orders.lastUpdated, orders: orders.value ?? [])
        let previous = saveTask
        saveTask = Task.detached(priority: .utility) {
            await previous?.value
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            guard let data = try? encoder.encode(cache) else { return }
            try? FileManager.default.createDirectory(at: orderCacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: orderCacheURL, options: .atomic)
        }
    }

    /// Waits for pending order cache writes.
    func flushOrderCache() async { await saveTask?.value }

    private nonisolated static func loadOrders(from url: URL) async -> OrderCache? {
        await Task.detached(priority: .userInitiated) {
            guard let data = try? Data(contentsOf: url) else { return nil }
            return try? PropertyListDecoder().decode(OrderCache.self, from: data)
        }.value
    }
}
