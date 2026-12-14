import Foundation

/// BrickStore's access to bricklink.com: the access token BrickLink issues BrickStore, and the
/// pages BrickStore reads (store inventory, orders, carts, wanted lists).
extension BrickLink.AccountClient: BrickLink.AccountService {
    public nonisolated var features: BrickLink.AccountFeatures {
        [.storeInventory, .receivedOrders, .placedOrders, .orderContacts, .carts, .wantedLists]
    }

    public nonisolated var signInForm: BrickLink.SignInForm {
        BrickLink.SignInForm(
            fields: [.init(id: "accessToken", title: String(localized: "Access Token"))],
            instructions: String(localized: "On BrickLink, open BrickStore Access Management, choose Renew Token, then Copy to Clipboard and paste it here."),
            helpTitle: String(localized: "Open BrickStore Access Management"),
            helpURL: BrickLink.WebPage.accessManagement)
    }

    public nonisolated func credential(from values: [String: String]) throws -> String {
        let token = values["accessToken"] ?? ""
        guard Self.isWellFormed(accessToken: token) else { throw BrickLink.AccountError.malformedCredentials }
        return token
    }

    public nonisolated func isDemo(_ credential: String?) -> Bool { Self.isDemo(accessToken: credential) }

    public func setCredential(_ credential: String?) { setAccessToken(credential) }

    public func orders(_ query: BrickLink.OrderQuery, catalog: BrickLink.Catalog?) async throws -> [BrickLink.Order] {
        try await orders(query, catalog: catalog, today: .now)
    }

    public func inventory(for order: BrickLink.Order, catalog: BrickLink.Catalog?) async throws
        -> (inventory: BrickLink.Inventory, report: BrickLink.ParseReport) {
        try order.inventory(catalog: catalog)
    }

    public func contact(for order: BrickLink.Order) async throws -> (address: String, phone: String)? {
        try await addressAndPhone(for: order)
    }
}

extension BrickLinkAccount {
    /// BrickStock's account: the BrickStore access token in the iCloud Keychain, or the offline demo account.
    public static func brickStore(demo: Bool = false) -> BrickLinkAccount {
        if demo {
            return BrickLinkAccount(service: BrickLink.AccountClient(),
                                    credentials: BrickLink.InMemoryCredentialStore(credential: BrickLink.AccountClient.demoAccessToken),
                                    orderCacheURL: nil)
        }
        return BrickLinkAccount(service: BrickLink.AccountClient(),
                                credentials: BrickLink.KeychainCredentialStore(account: "access-token"),
                                orderCacheURL: URL.cachesDirectory.appending(path: "BrickStoreKit/orders.plist"))
    }
}

extension Workspace {
    /// BrickStock's workspace: BrickStore's catalog database and affiliate price guides, and the
    /// BrickStore-token account. Keeps its data where BrickStoreKit always has.
    public static func brickStore(library: Library = Library(), recents: RecentFiles = RecentFiles(),
                                  account: BrickLinkAccount = .brickStore(), pickProgress: PickProgress? = nil,
                                  brickLinkFolderURL: URL = brickStoreFolderURL.appending(path: "BrickLink")) -> Workspace {
        Workspace(catalog: brickStoreCatalogStore(), priceGuides: brickStorePriceGuides, library: library, recents: recents,
                  account: account, pickProgress: pickProgress, brickLinkFolderURL: brickLinkFolderURL)
    }

    /// `Application Support/BrickStoreKit`.
    public nonisolated static var brickStoreFolderURL: URL {
        URL.applicationSupportDirectory.appending(path: "BrickStoreKit", directoryHint: .isDirectory)
    }

    /// The catalog from BrickStore's database, in `Application Support/BrickStoreKit`.
    public static func brickStoreCatalogStore() -> CatalogStore {
        CatalogStore(source: BrickStoreCatalogSource(), directory: brickStoreFolderURL)
    }

    /// Affiliate price guides, keyed with the catalog database's API key.
    public static func brickStorePriceGuides(_ catalog: CatalogStore) -> (any BrickLink.PriceGuideProvider)? {
        BrickStoreCatalogSource.apiKeys(forCatalogAt: catalog.fileURL)["affiliate"].map { AffiliatePriceGuideProvider(apiKey: $0) }
    }
}
