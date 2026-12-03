import Foundation

/// A BrickLink inventory downloaded into a `.bsx` working copy, so edits survive relaunches until
/// they're uploaded (or the copy is downloaded again).
public struct BrickLinkCopy: Codable, Hashable, Sendable {
    public var title: String
    public var downloaded: Date
}

/// BrickLink inventories as documents: the store inventory, orders, carts and wanted lists open as
/// working copies in `brickLinkFolderURL`, with the same undo, autosave and table as library files.
extension Workspace {
    /// `Application Support/BrickStoreKit/BrickLink` (not synced: it belongs to this device's download).
    public nonisolated static var defaultBrickLinkFolderURL: URL {
        URL.applicationSupportDirectory.appending(path: "BrickStoreKit/BrickLink")
    }

    public func title(for source: BrickLink.Source) -> String {
        if let copy = brickLinkCopies[source] { return copy.title }
        switch source {
        case .store:
            return String(localized: "Store Inventory")
        case let .order(id):
            return account.orders.value?.first { $0.id == id }?.title ?? String(localized: "Order #\(id)")
        case let .cart(sellerID):
            return account.carts.value?.first { $0.sellerID == sellerID }?.title ?? String(localized: "Cart")
        case let .wantedList(id):
            return account.wantedLists.value?.first { $0.id == id }?.title ?? String(localized: "Wanted List")
        case .allWantedLists:
            return String(localized: "All Wanted Lists")
        }
    }

    /// What a BrickLink inventory is for: the store's lots are a store's, wanted lists are builds, carts
    /// and placed orders purchases. Received orders are lots sold from the store, so they're a store's too.
    public func purpose(for source: BrickLink.Source) -> BrickLink.InventoryPurpose {
        switch source {
        case .store: .store
        case let .order(id): account.orders.value?.first { $0.id == id }?.kind == .received ? .store : .purchase
        case .cart: .purchase
        case .wantedList, .allWantedLists: .build
        }
    }

    /// The working copy of `source`, downloading it first if there's none.
    public func open(_ source: BrickLink.Source) async throws -> InventoryID {
        if brickLinkCopies[source] != nil { return .brickLink(source) }
        return try await download(source)
    }

    /// Downloads `source` into its working copy, replacing any edits. An open document reloads
    /// (dropping its undo history). Order lots come from the order cache.
    @discardableResult
    public func download(_ source: BrickLink.Source) async throws -> InventoryID {
        var (inventory, title) = try await fetch(source)
        inventory.purpose = purpose(for: source)
        let id = InventoryID.brickLink(source)
        let document = documents[id]
        // Let a pending autosave land first, so it can't overwrite the download.
        await document?.save()
        let data = inventory.bsxData(changelogID: database.database?.latestChangelogID ?? 0)
        let folder = brickLinkFolderURL, url = folder.appending(path: source.fileName)
        try await Task.detached {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try FileCoordination.write(data, to: url)
        }.value
        brickLinkCopies[source] = BrickLinkCopy(title: title, downloaded: .now)
        saveBrickLinkIndex()
        if let document {
            document.customTitle = title
            await document.load(database: await loadedDatabase())
        }
        return id
    }

    /// What `refresh(_:)` did.
    public enum RefreshResult: Hashable, Sendable {
        /// The store was merged into its working copy.
        case merged(BrickLink.Inventory.StoreSyncReport)
        /// A fresh download replaced the working copy (it had no edits).
        case replaced
        /// The working copy had edits: it was saved to the library as this inventory first, then replaced.
        case replacedAfterSaving(InventoryID)
    }

    /// Brings a working copy up to date without losing anything: the store merges (`syncStore()`);
    /// orders, carts and wanted lists are read-only on BrickLink, so they're replaced — after saving an
    /// edited copy to the library.
    @discardableResult
    public func refresh(_ source: BrickLink.Source) async throws -> RefreshResult {
        if source == .store { return .merged(try await syncStore()) }
        var saved: InventoryID?
        if let document = await loadedDocument(for: .brickLink(source)), document.inventory.hasChanges {
            saved = try await saveToLibrary(source)
        }
        try await download(source)
        return saved.map(RefreshResult.replacedAfterSaving) ?? .replaced
    }

    /// Downloads the store inventory and merges it into the working copy as one undoable step
    /// (`Inventory.sync(withStore:)`): BrickLink's changes apply, edits it doesn't have are kept, lots
    /// BrickLink now has stop counting as changed. Without a working copy this is `download(.store)`.
    @discardableResult
    public func syncStore() async throws -> BrickLink.Inventory.StoreSyncReport {
        guard let document = await loadedDocument(for: .brickLink(.store)), document.state == .ready else {
            try await download(.store)
            return .init()
        }
        let (store, _) = try await fetch(.store)
        var report = BrickLink.Inventory.StoreSyncReport()
        document.modify(String(localized: "Update from BrickLink")) { report = $0.sync(withStore: store) }
        brickLinkCopies[.store]?.downloaded = .now
        saveBrickLinkIndex()
        await document.save()
        return report
    }

    /// The document of a working copy once it has loaded; `nil` if there's no copy.
    private func loadedDocument(for id: InventoryID) async -> InventoryDocument? {
        guard let document = document(for: id) else { return nil }
        for await state in Observations({ @MainActor in document.state }) where state != .loading {
            break
        }
        return document
    }

    /// Deletes a working copy (and forgets its document).
    public func discard(_ source: BrickLink.Source) async throws {
        documents[.brickLink(source)] = nil
        brickLinkCopies[source] = nil
        saveBrickLinkIndex()
        let url = brickLinkFolderURL.appending(path: source.fileName)
        try await Task.detached {
            if FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) {
                try FileManager.default.removeItem(at: url)
            }
        }.value
    }

    /// Saves a copy of a BrickLink inventory (downloading it if needed) into the library.
    public func saveToLibrary(_ source: BrickLink.Source) async throws -> InventoryID {
        let id = try await open(source)
        let data: Data
        if let document = documents[id], document.state == .ready {
            data = document.bsxData()
        } else {
            let url = brickLinkFolderURL.appending(path: source.fileName)
            data = try await Task.detached { try FileCoordination.read(url).data }.value
        }
        await library.start()
        let name = title(for: source).replacing(/[\/:]/, with: "-")
        return try await library.create(named: name, data: data).id
    }

    /// Signs out of BrickLink, deleting everything downloaded with the account (including working copies).
    public func signOut() async throws {
        try await account.signOut()
        for source in brickLinkCopies.keys { documents[.brickLink(source)] = nil }
        brickLinkCopies = [:]
        let folder = brickLinkFolderURL
        try? await Task.detached { try FileManager.default.removeItem(at: folder) }.value
    }

    // MARK: Plumbing

    private func fetch(_ source: BrickLink.Source) async throws -> (BrickLink.Inventory, String) {
        switch source {
        case .store:
            return (try await account.updateStore().inventory, String(localized: "Store Inventory"))
        case let .order(id):
            var order = account.orders.value?.first { $0.id == id }
            if order == nil { order = try await account.updateOrders(.id(id)).first { $0.id == id } }
            guard let order else { throw BrickLink.AccountError.notFound(String(localized: "Order #\(id)")) }
            return (try await account.inventory(for: order).inventory, order.title)
        case let .cart(sellerID):
            var cart = account.carts.value?.first { $0.sellerID == sellerID }
            if cart == nil { cart = try await account.updateCarts().first { $0.sellerID == sellerID } }
            guard let cart else { throw BrickLink.AccountError.notFound(String(localized: "This cart")) }
            return (try await account.inventory(for: cart).inventory, cart.title)
        case let .wantedList(id):
            var list = account.wantedLists.value?.first { $0.id == id }
            if list == nil { list = try await account.updateWantedLists().first { $0.id == id } }
            guard let list else { throw BrickLink.AccountError.notFound(String(localized: "This wanted list")) }
            return (try await account.inventory(for: list).inventory, list.title)
        case .allWantedLists:
            let lists = try await account.updateWantedLists()
            var all = BrickLink.Inventory(lots: [], currencyCode: "USD")
            for list in lists {
                let inventory = try await account.inventory(for: list).inventory
                all.currencyCode = inventory.currencyCode
                all.lots += inventory.lots
            }
            return (all, String(localized: "All Wanted Lists"))
        }
    }

    private struct BrickLinkIndex: Codable {
        var copies: [BrickLink.Source: BrickLinkCopy]
    }

    private var brickLinkIndexURL: URL { brickLinkFolderURL.appending(path: "index.plist") }

    /// Small and rarely written; done synchronously so it never lags behind the files.
    func saveBrickLinkIndex() {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        guard let data = try? encoder.encode(BrickLinkIndex(copies: brickLinkCopies)) else { return }
        try? FileManager.default.createDirectory(at: brickLinkFolderURL, withIntermediateDirectories: true)
        try? data.write(to: brickLinkIndexURL, options: .atomic)
    }

    /// The index, keeping only entries whose file exists.
    nonisolated static func loadBrickLinkIndex(in folder: URL) -> [BrickLink.Source: BrickLinkCopy] {
        guard let data = try? Data(contentsOf: folder.appending(path: "index.plist")),
              let index = try? PropertyListDecoder().decode(BrickLinkIndex.self, from: data) else { return [:] }
        return index.copies.filter { source, _ in
            FileManager.default.fileExists(atPath: folder.appending(path: source.fileName).path(percentEncoded: false))
        }
    }
}
