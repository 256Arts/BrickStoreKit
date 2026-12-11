import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - Models

/// Filters for `WorkspaceActions.catalogQuery` (MCP `catalog_query`). All optional; they combine.
public struct CatalogQuery: Hashable, Sendable {
    /// Catalog browser search text (`ItemQuery.text`: terms, `"phrases"`, `-excluded`, part color codes).
    public var text: String?
    /// Part of the item ID (case-insensitive).
    public var itemID: String?
    /// Part of the item name (case- and diacritic-insensitive).
    public var itemName: String?
    /// Type name or letter.
    public var itemType: String?
    /// Part of a category name: the first matching category (main or additional) is used.
    public var category: String?
    /// Only items known in this color.
    public var color: ColorReference?
    /// Only items sharing a relationship with this item (its `itemType` is required).
    public var relatedTo: ItemReference?
    /// Part of a relationship type name, narrowing `relatedTo`.
    public var relationship: String?
    /// Items still produced in or after this year.
    public var yearMin: Int?
    /// Items released in or before this year.
    public var yearMax: Int?
    /// At most this many items are returned (capped at `maxCatalogResults`).
    public var limit: Int

    public init(text: String? = nil, itemID: String? = nil, itemName: String? = nil, itemType: String? = nil,
                category: String? = nil, color: ColorReference? = nil, relatedTo: ItemReference? = nil,
                relationship: String? = nil, yearMin: Int? = nil, yearMax: Int? = nil,
                limit: Int = WorkspaceActions.maxCatalogResults) {
        self.text = text
        self.itemID = itemID
        self.itemName = itemName
        self.itemType = itemType
        self.category = category
        self.color = color
        self.relatedTo = relatedTo
        self.relationship = relationship
        self.yearMin = yearMin
        self.yearMax = yearMax
        self.limit = limit
    }
}

/// A catalog item as the actions report it.
public struct CatalogItem: Hashable, Sendable, Codable {
    public var id: String
    public var name: String
    /// Item type letter (`P`).
    public var typeID: String
    public var typeName: String
    public var category: String?
    public var yearReleased: Int?
    /// Only when different from `yearReleased`.
    public var yearLastProduced: Int?

    public init(_ item: BrickLink.Item) {
        id = item.id
        name = item.name
        typeID = item.itemTypeID.map(String.init) ?? ""
        typeName = item.itemType?.name ?? ""
        category = item.category?.name
        yearReleased = item.yearReleased
        yearLastProduced = item.yearLastProduced == item.yearReleased ? nil : item.yearLastProduced
    }

    /// `P3001`: the type letter followed by the ID (`Item.itemTypeAndID`).
    public var itemTypeAndID: String { typeID + id }
}

public struct CatalogQueryResult: Hashable, Sendable, Codable {
    /// All matches, of which `items` holds the first `limit`.
    public var totalCount: Int
    public var items: [CatalogItem]
}

/// Valid values for catalog arguments (MCP `catalog_schema`).
public struct CatalogSchema: Hashable, Sendable, Codable {
    public struct ItemType: Hashable, Sendable, Codable {
        public var id: String
        public var name: String
    }

    public var itemTypes: [ItemType]
    public var categories: [String]
    public var colors: [String]
    public var relationships: [String]
}

/// An item and color to look up (MCP `catalog_price_guide` entries).
public struct PriceGuideRequest: Hashable, Sendable {
    public var item: ItemReference
    /// Required for item types with colors, ignored otherwise.
    public var color: ColorReference?

    public init(item: ItemReference, color: ColorReference? = nil) {
        self.item = item
        self.color = color
    }
}

/// One price guide, in USD, or why it isn't available.
public struct PriceGuideResult: Hashable, Sendable, Codable {
    public struct Prices: Hashable, Sendable, Codable {
        public var min: Double
        public var avg: Double
        /// Weighted by quantity.
        public var qtyAvg: Double
        public var max: Double
    }

    public struct Stats: Hashable, Sendable, Codable {
        /// Items (BrickLink's `unit_quantity`).
        public var totalQuantity: Int
        public var lots: Int
        public var prices: Prices

        init(_ stats: BrickLink.PriceGuide.Stats) {
            totalQuantity = stats.quantity
            lots = stats.lots
            prices = Prices(min: stats.lowest, avg: stats.average, qtyAvg: stats.quantityAverage, max: stats.highest)
        }
    }

    public struct Period: Hashable, Sendable, Codable {
        public var new: Stats
        public var used: Stats
    }

    public var itemID: String
    public var itemType: String?
    public var itemName: String?
    public var color: String?
    public var currency: String?
    public var lastUpdated: Date?
    /// Sales in the last six months.
    public var lastSixMonths: Period?
    /// Items for sale now.
    public var current: Period?
    /// Set instead of the prices when the lookup failed.
    public var error: String?

    /// The full guide (for App Intents, which want typed values).
    public var priceGuide: BrickLink.PriceGuide?

    enum CodingKeys: String, CodingKey {
        case itemID, itemType, itemName, color, currency, lastUpdated, lastSixMonths, current, error
    }

    init(itemID: String, error: String) {
        self.itemID = itemID
        self.error = error
    }

    init(_ pg: BrickLink.PriceGuide, item: BrickLink.Item, color: BrickLink.Color) {
        itemID = item.id
        itemType = item.itemType?.name
        itemName = item.name
        self.color = item.itemType?.hasColors == true ? color.name : nil
        currency = "USD"
        lastUpdated = pg.lastUpdated
        lastSixMonths = Period(new: Stats(pg[.recentSales, .new]), used: Stats(pg[.recentSales, .used]))
        current = Period(new: Stats(pg[.current, .new]), used: Stats(pg[.current, .used]))
        priceGuide = pg
    }
}

/// An item's catalog picture (MCP `catalog_picture`), as BrickLink serves it.
public struct CatalogPicture: Hashable, Sendable {
    public var item: CatalogItem
    /// `nil` for item types without colors.
    public var color: String?
    /// The encoded image, usually PNG.
    public var data: Data
    public var mimeType: String

    /// "Brick 2 x 4 (3001), color: Red", as BrickStore captions it.
    public var caption: String {
        if let color { "\(item.name) (\(item.id)), color: \(color)" } else { "\(item.name) (\(item.id))" }
    }
}

// MARK: - Actions

extension WorkspaceActions {
    /// Searches the catalog (MCP `catalog_query`). Items come in catalog browser order: exact ID
    /// matches first, then by ID.
    public func catalogQuery(_ query: CatalogQuery) async throws -> CatalogQueryResult {
        await prepare()
        guard let index = await workspace.catalogIndex() else { throw ActionError.catalogUnavailable }
        return try await Self.run(query, on: index)
    }

    @concurrent
    nonisolated static func run(_ query: CatalogQuery, on index: BrickLink.CatalogIndex) async throws -> CatalogQueryResult {
        let db = index.catalog
        func trimmed(_ s: String?) -> String? {
            let t = s?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return t.isEmpty ? nil : t
        }

        var itemQuery = BrickLink.ItemQuery(text: trimmed(query.text) ?? "")
        if let type = trimmed(query.itemType) {
            guard let itemType = db.itemType(named: type) else { throw ActionError.unknownItemType(type) }
            itemQuery.itemTypeIndex = itemType.index
        }
        if let name = trimmed(query.category) {
            guard let category = db.categories.first(where: { $0.name.localizedCaseInsensitiveContains(name) }) else {
                throw ActionError.unknownCategory(name)
            }
            itemQuery.categoryIndex = category.index
        }
        if let color = query.color {
            itemQuery.colorIndex = try db.resolveColor(color).index
        }

        var related: Set<Int>?
        if let reference = query.relatedTo {
            guard trimmed(reference.itemType) != nil else { throw ActionError.unknownItemType("") }
            let item = try db.resolveItem(reference)
            var relationshipID: UInt32?
            if let name = trimmed(query.relationship) {
                guard let relationship = db.relationships.first(where: { $0.name.localizedCaseInsensitiveContains(name) }) else {
                    throw ActionError.unknownRelationship(name)
                }
                relationshipID = relationship.id
            }
            var peers = Set<Int>()
            for match in item.relationshipMatches where relationshipID == nil || match.relationshipID == relationshipID {
                peers.formUnion(match.itemIndexes.map(Int.init))
            }
            peers.remove(item.index)
            related = peers
        }

        // Narrow the scan with the ID/name as phrases; the exact substring checks follow.
        let itemID = trimmed(query.itemID), itemName = trimmed(query.itemName)
        for part in [itemID, itemName].compactMap(\.self) {
            let words = part.replacing("\"", with: " ").split(whereSeparator: \.isWhitespace).joined(separator: " ")
            if !words.isEmpty { itemQuery.text += " \"\(words)\"" }
        }

        guard let found = index.search(itemQuery) else { throw CancellationError() }
        let limit = min(max(query.limit, 0), WorkspaceActions.maxCatalogResults)
        var items: [CatalogItem] = []
        var total = 0
        for item in found.items {
            if let related, !related.contains(item.index) { continue }
            if query.yearMin != nil || query.yearMax != nil {
                guard let released = item.yearReleased else { continue }
                if let yearMin = query.yearMin, (item.yearLastProduced ?? released) < yearMin { continue }
                if let yearMax = query.yearMax, released > yearMax { continue }
            }
            if let itemID, !item.id.localizedCaseInsensitiveContains(itemID) { continue }
            if let itemName, item.name.range(of: itemName, options: [.caseInsensitive, .diacriticInsensitive]) == nil { continue }
            total += 1
            if items.count < limit { items.append(CatalogItem(item)) }
        }
        return CatalogQueryResult(totalCount: total, items: items)
    }

    /// The item types, categories, colors and relationship types (MCP `catalog_schema`).
    public func catalogSchema() async throws -> CatalogSchema {
        let db = try await catalog()
        return CatalogSchema(itemTypes: db.itemTypes.map { .init(id: String($0.id), name: $0.name) },
                             categories: db.categories.map(\.name),
                             colors: db.colors.map(\.name),
                             relationships: db.relationships.map(\.name))
    }

    /// An item's picture in a color (MCP `catalog_picture`): cached, else downloaded from BrickLink.
    /// `color` is required for item types with colors, ignored otherwise.
    public func catalogPicture(_ reference: ItemReference, color: ColorReference? = nil) async throws -> CatalogPicture {
        let db = try await catalog()
        let item = try db.resolveItem(reference)
        let color = try db.resolveLotColor(color, for: item)
        guard let key = BrickLink.Picture.Key(item: item, color: color) else {
            throw ActionError.itemNotFound(id: item.id, itemType: reference.itemType ?? "Part")
        }
        let picture = try await workspace.pictures.picture(for: key)
        guard let data = picture.data else { throw ActionError.pictureUnavailable(itemID: item.id) }
        let type = CGImageSourceCreateWithData(data as CFData, nil).flatMap(CGImageSourceGetType)
            .flatMap { UTType($0 as String) }
        return CatalogPicture(item: CatalogItem(item), color: item.itemType?.hasColors == true ? color.name : nil,
                              data: data, mimeType: type?.preferredMIMEType ?? "image/png")
    }

    /// Catalog items by `P3001`-style type-and-ID (`Item.itemTypeAndID`), skipping unknown ones.
    public func catalogItems(_ typeAndIDs: [String]) async throws -> [BrickLink.Item] {
        let db = try await catalog()
        return typeAndIDs.compactMap { s in s.first.flatMap { db.item(typeID: $0, id: String(s.dropFirst())) } }
    }

    /// Price guides, one result per request in the same order (MCP `catalog_price_guide`). Uncached
    /// guides are fetched in as few batches as possible; one bad request doesn't fail the others.
    public func priceGuides(_ requests: [PriceGuideRequest], forceUpdate: Bool = false) async throws -> [PriceGuideResult] {
        guard !requests.isEmpty else { throw ActionError.nothingSupplied("items") }
        let db = try await catalog()
        typealias Resolved = (item: BrickLink.Item, color: BrickLink.Color, key: BrickLink.PriceGuide.Key)
        let resolved: [Result<Resolved, ActionError>] = requests.map { request in
            Result { () throws(ActionError) -> Resolved in
                let item = try db.resolveItem(request.item)
                let color = try db.resolveLotColor(request.color, for: item)
                guard let key = BrickLink.PriceGuide.Key(item: item, color: color) else {
                    throw .itemNotFound(id: item.id, itemType: request.item.itemType ?? "Part")
                }
                return (item, color, key)
            }
        }
        let keys = Set(resolved.compactMap { try? $0.get().key })
        var fetched: [BrickLink.PriceGuide.Key: Result<BrickLink.PriceGuide, any Error>] = [:]
        if !keys.isEmpty {
            guard let cache = await workspace.priceGuides() else { throw ActionError.catalogUnavailable }
            fetched = await Self.fetch(keys, from: cache, forceUpdate: forceUpdate, timeout: priceGuideTimeout)
        }
        return zip(requests, resolved).map { request, result in
            switch result {
            case let .failure(error):
                return PriceGuideResult(itemID: request.item.id, error: error.errorDescription ?? "")
            case let .success((item, color, key)):
                switch fetched[key] {
                case let .success(pg)?: return PriceGuideResult(pg, item: item, color: color)
                case let .failure(error)?: return PriceGuideResult(itemID: item.id, error: error.localizedDescription)
                case nil: return PriceGuideResult(itemID: item.id, error: String(localized: "The price guide isn’t available yet: it’s still being fetched. Try again shortly."))
                }
            }
        }
    }

    /// Fetches concurrently (the cache batches them) until all are in or `timeout` passes.
    nonisolated static func fetch(_ keys: Set<BrickLink.PriceGuide.Key>, from cache: BrickLink.PriceGuideCache, forceUpdate: Bool,
                                  timeout: Duration) async -> [BrickLink.PriceGuide.Key: Result<BrickLink.PriceGuide, any Error>] {
        enum Event: Sendable {
            case fetched(BrickLink.PriceGuide.Key, Result<BrickLink.PriceGuide, any Error>)
            case cancelled
            case timedOut
        }
        return await withTaskGroup(of: Event.self) { group in
            for key in keys {
                group.addTask {
                    do {
                        guard let pg = try await cache.priceGuide(for: key, forceUpdate: forceUpdate, urgent: true) else { throw CancellationError() }
                        return .fetched(key, .success(pg))
                    } catch is CancellationError {
                        return .cancelled
                    } catch {
                        return .fetched(key, .failure(error))
                    }
                }
            }
            group.addTask {
                do { try await Task.sleep(for: timeout) } catch { return .cancelled }
                return .timedOut
            }
            var results: [BrickLink.PriceGuide.Key: Result<BrickLink.PriceGuide, any Error>] = [:]
            loop: for await event in group {
                switch event {
                case let .fetched(key, result):
                    results[key] = result
                    if results.count == keys.count { break loop }
                case .cancelled:
                    continue
                case .timedOut:
                    break loop
                }
            }
            // Cancelled callers detach from the shared fetches, which carry on for the cache.
            group.cancelAll()
            return results
        }
    }
}
