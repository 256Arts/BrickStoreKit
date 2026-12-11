import Foundation
import Observation

/// Everything the app shares across windows: the catalog, the library, recent files and the open
/// inventories (one `InventoryDocument` per inventory, however many windows show it).
@MainActor @Observable
public final class Workspace {
    public let catalog: CatalogStore
    public let library: Library
    public let recents: RecentFiles
    public let account: BrickLinkAccount
    /// Item pictures, shared by every window.
    public let pictures: BrickLink.PictureCache
    /// Currency rates for converting inventories and price guide prices.
    public let exchangeRates: ExchangeRateStore
    /// Which lots of received orders have been picked, synced through iCloud.
    public let pickProgress: PickProgress

    /// Created on first use and kept for the session (documents are small; undo history survives
    /// switching away and back).
    @ObservationIgnored var documents: [InventoryID: InventoryDocument] = [:]
    /// Where BrickLink working copies live (`Workspace+BrickLink.swift`).
    public let brickLinkFolderURL: URL
    /// The BrickLink working copies, by source.
    public internal(set) var brickLinkCopies: [BrickLink.Source: BrickLinkCopy] = [:]
    /// An inventory something outside the windows asked to show (an App Intent, Spotlight, MCP):
    /// the app shows it and sets this back to `nil`.
    public var requestedInventory: InventoryID?
    @ObservationIgnored private var started = false
    @ObservationIgnored private var priceGuideCache: BrickLink.PriceGuideCache?
    @ObservationIgnored private var catalogIndex: BrickLink.CatalogIndex?
    @ObservationIgnored private var pendingCatalogIndex: (catalog: BrickLink.Catalog, task: Task<BrickLink.CatalogIndex, Never>)?

    public init(catalog: CatalogStore = Workspace.defaultCatalogStore(), library: Library = Library(), recents: RecentFiles = RecentFiles(),
                account: BrickLinkAccount = BrickLinkAccount(), pictures: BrickLink.PictureCache = BrickLink.PictureCache(),
                exchangeRates: ExchangeRateStore = ExchangeRateStore(),
                pickProgress: PickProgress? = nil,
                brickLinkFolderURL: URL = Workspace.defaultBrickLinkFolderURL) {
        self.catalog = catalog
        self.library = library
        self.recents = recents
        self.account = account
        self.pictures = pictures
        self.exchangeRates = exchangeRates
        self.pickProgress = pickProgress ?? PickProgress()
        self.brickLinkFolderURL = brickLinkFolderURL
        brickLinkCopies = Self.loadBrickLinkIndex(in: brickLinkFolderURL)
        account.catalog = { [weak self] in await self?.loadedCatalog() }
        library.onItemsChanged = { [weak self] items in self?.libraryDidChange(items) }
    }

    /// Loads the catalog and lists the library.
    public func start() async {
        guard !started else { return await library.start() }
        started = true
        catalog.start()
        Task { try? await exchangeRates.refreshIfStale() }
        await account.start()
        await library.start()
    }

    // MARK: Documents

    /// The open document for `id`, opening (and loading) it if needed. `nil` if the file is gone.
    public func document(for id: InventoryID) -> InventoryDocument? {
        if let document = documents[id] { return document }
        let document: InventoryDocument
        switch id {
        case let .library(fileName):
            guard let url = library.url(forFileName: fileName) else { return nil }
            document = InventoryDocument(id: id, fileURL: url)
        case let .recent(uuid):
            guard let url = try? recents.url(for: uuid) else { return nil }
            document = InventoryDocument(id: id, fileURL: url, securityScoped: true)
        case let .brickLink(source):
            guard let copy = brickLinkCopies[source] else { return nil }
            document = InventoryDocument(id: id, fileURL: brickLinkFolderURL.appending(path: source.fileName))
            document.customTitle = copy.title
            document.defaultPurpose = purpose(for: source)
        }
        document.changelogID = { [weak self] in self?.catalog.catalog?.latestChangelogID ?? 0 }
        documents[id] = document
        Task { await document.load(catalog: await loadedCatalog()) }
        return document
    }

    /// Documents that are open right now (for Save All, the action layer and the MCP server).
    public var openDocuments: [InventoryDocument] { Array(documents.values) }

    /// The display name of an inventory without opening it.
    public func title(for id: InventoryID) -> String? {
        switch id {
        case let .library(fileName): (fileName as NSString).deletingPathExtension
        case let .recent(uuid): recents.entry(uuid)?.name
        case let .brickLink(source): title(for: source)
        }
    }

    /// Opens a file from Files/Finder, a file importer or a drop: library files by name, anything
    /// else in place, remembered in recents. Call with access to `url` (security scope) held.
    public func open(_ url: URL) throws -> InventoryID {
        if let fileName = library.fileName(for: url) {
            return .library(fileName)
        }
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        let entry = try recents.add(url)
        return .recent(entry.id)
    }

    /// The catalog from BrickStore's database, in `Application Support/BrickStoreKit`.
    public static func defaultCatalogStore() -> CatalogStore {
        CatalogStore(source: BrickStoreCatalogSource(),
                     directory: URL.applicationSupportDirectory.appending(path: "BrickStoreKit", directoryHint: .isDirectory))
    }

    /// Waits for the catalog to finish its first load, so inventories resolve their items. Gives
    /// up (returning `nil`) if it can't be loaded — lots then stay incomplete but round-trip intact.
    public func loadedCatalog() async -> BrickLink.Catalog? {
        let store = catalog
        for await state in Observations({ @MainActor in store.state }) where state != .loading {
            break
        }
        return store.catalog
    }

    /// The shared price guide cache (using the catalog's affiliate API key), created once the catalog
    /// is loaded; `nil` if it can't be loaded.
    public func priceGuides() async -> BrickLink.PriceGuideCache? {
        if let priceGuideCache { return priceGuideCache }
        guard await loadedCatalog() != nil else { return nil }
        if let priceGuideCache { return priceGuideCache }
        let key = BrickStoreCatalogSource.apiKeys(forCatalogAt: catalog.fileURL)["affiliate"]
        let cache = BrickLink.PriceGuideCache(provider: key.map { AffiliatePriceGuideProvider(apiKey: $0) })
        priceGuideCache = cache
        return cache
    }

    /// The catalog search index for the item browser, built off the main actor on first use and
    /// again after a catalog update; `nil` if the catalog can't be loaded.
    public func catalogIndex() async -> BrickLink.CatalogIndex? {
        guard let catalog = await loadedCatalog() else { return nil }
        if let catalogIndex, catalogIndex.catalog === catalog { return catalogIndex }
        if let pending = pendingCatalogIndex, pending.catalog === catalog { return await pending.task.value }
        let task = Task.detached(priority: .userInitiated) { BrickLink.CatalogIndex(catalog: catalog) }
        pendingCatalogIndex = (catalog, task)
        let index = await task.value
        if pendingCatalogIndex?.catalog === catalog {
            catalogIndex = index
            pendingCatalogIndex = nil
        }
        return index
    }

    /// Saves every document with unsaved changes (on backgrounding / quitting).
    public func saveAll() async {
        for document in documents.values where document.hasUnsavedChanges {
            await document.save()
        }
    }

    /// Saves every document with unsaved changes, blocking (the app is quitting).
    public func saveAllNow() {
        for document in documents.values { document.saveNow() }
    }

    // MARK: Library

    /// Creates an empty inventory in the library. Nothing is asked up front: it's a collection until
    /// the user says otherwise.
    /// - Parameter currencyCode: The inventory's currency; the system's currency by default.
    public func newInventory(named name: String, currencyCode: String? = nil,
                             purpose: BrickLink.InventoryPurpose = .collection) async throws -> InventoryID {
        await library.start()
        let currency = currencyCode ?? Locale.current.currency?.identifier ?? "USD"
        var inventory = BrickLink.Inventory(currencyCode: currency)
        inventory.purpose = purpose
        let data = inventory.bsxData(changelogID: catalog.catalog?.latestChangelogID ?? 0)
        return try await library.create(named: name, data: data).id
    }

    /// Saves a copy of `document` into the library.
    public func saveToLibrary(_ document: InventoryDocument, named name: String) async throws -> InventoryID {
        await library.start()
        return try await library.create(named: name, data: document.bsxData()).id
    }

    /// Copies an inventory into the library with its current edits (File > Duplicate): “Name copy”,
    /// or a BrickLink inventory under its own name (Duplicate to Library).
    public func duplicate(_ id: InventoryID) async throws -> InventoryID {
        if case let .brickLink(source) = id { return try await saveToLibrary(source) }
        guard let document = document(for: id), document.state == .ready else { throw CocoaError(.fileReadUnknown) }
        let name = String(localized: "\(document.title) copy").replacing(/[\/:]/, with: "-")
        return try await saveToLibrary(document, named: name)
    }

    /// Saves an inventory into the library (an import, or an order, cart, wanted list or the store from
    /// `account`). Its purpose is recorded, so later edits can't change what it's inferred to be.
    public func saveToLibrary(_ inventory: BrickLink.Inventory, named name: String) async throws -> InventoryID {
        await library.start()
        var inventory = inventory
        inventory.purpose = inventory.purpose
        let changelogID = catalog.catalog?.latestChangelogID ?? 0
        return try await library.create(named: name, data: inventory.bsxData(changelogID: changelogID)).id
    }

    /// Renames a library inventory; returns its new id.
    public func rename(_ id: InventoryID, to name: String) async throws -> InventoryID {
        guard case let .library(fileName) = id, let item = library.item(named: fileName) else { return id }
        await documents[id]?.save()
        let renamed = try await library.rename(item, to: name)
        if let document = documents.removeValue(forKey: id) {
            document.fileDidMove(to: renamed.url, id: renamed.id)
            documents[renamed.id] = document
        }
        return renamed.id
    }

    /// Moves a library inventory to the Trash, or removes an external file from the library (it stays on disk).
    public func delete(_ id: InventoryID) async throws {
        switch id {
        case let .library(fileName):
            guard let item = library.item(named: fileName) else { return }
            try await library.delete(item)
        case let .recent(uuid):
            recents.remove(uuid)
        case let .brickLink(source):
            try await discard(source)
        }
        documents[id] = nil
    }

    private func libraryDidChange(_ items: [Library.Item]) {
        for item in items {
            guard let document = documents[item.id] else { continue }
            Task { await document.fileDidChange(modificationDate: item.modificationDate, catalog: catalog.catalog) }
        }
    }
}
