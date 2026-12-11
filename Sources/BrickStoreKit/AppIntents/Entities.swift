import AppIntents
import CoreGraphics
import CoreSpotlight
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// The App Intents in BrickStoreKit. The app lists it in its own package's `includedPackages`, owns
/// the `AppShortcutsProvider`, and registers its `Workspace` with `registerForAppIntents()`.
public struct BrickStoreKitAppIntents: AppIntentsPackage {}

extension Workspace {
    /// Makes this workspace the `@Dependency` of every BrickStoreKit intent and query. Call it from
    /// `App.init()`, which runs before Siri, Shortcuts or Spotlight can run an intent.
    public func registerForAppIntents() {
        AppDependencyManager.shared.add(dependency: self)
    }

    /// Puts every inventory in Spotlight (and drops ones that are gone). Call after launch and after
    /// inventories are added, renamed or deleted.
    public func updateSpotlightIndex() async {
        let entities = await actions.listInventories().map(InventoryEntity.init)
        let index = CSSearchableIndex.default()
        try? await index.deleteAppEntities(ofType: InventoryEntity.self)
        try? await index.indexAppEntities(entities)
    }
}

// MARK: - Item

/// A BrickLink catalog item. Its id (`P3001`: type letter + BrickLink ID) is stable across catalog updates.
public struct ItemEntity: AppEntity {
    public static let typeDisplayRepresentation = TypeDisplayRepresentation(
        name: "Catalog Item", numericFormat: "\(placeholder: .int) catalog items")
    public static let defaultQuery = ItemEntityQuery()

    public let id: String
    @Property(title: "Name") public var name: String
    @Property(title: "Item ID") public var itemID: String
    @Property(title: "Item Type") public var itemType: String
    @Property(title: "Category") public var category: String
    @Property(title: "Year Released") public var yearReleased: Int?

    public init(_ item: CatalogItem) {
        id = item.itemTypeAndID
        name = item.name
        itemID = item.id
        itemType = item.typeName
        category = item.category ?? ""
        yearReleased = item.yearReleased
    }

    var reference: ItemReference { ItemReference(id: itemID, itemType: String(id.prefix(1))) }

    public var displayRepresentation: DisplayRepresentation {
        let picture = id.first.map { BrickLink.Picture.Key(itemTypeID: $0, itemID: itemID, colorID: 0).url }
        return DisplayRepresentation(title: "\(name)", subtitle: "\(itemID) · \(itemType)",
                                     image: picture.map { DisplayRepresentation.Image(url: $0) })
    }
}

public struct ItemEntityQuery: EntityStringQuery {
    @Dependency private var workspace: Workspace

    public init() {}

    @MainActor
    public func entities(for identifiers: [String]) async throws -> [ItemEntity] {
        try await workspace.actions.catalogItems(identifiers).map { ItemEntity(CatalogItem($0)) }
    }

    /// Catalog browser search: IDs, name words, `"phrases"`, `-excluded` words, part color codes.
    @MainActor
    public func entities(matching string: String) async throws -> [ItemEntity] {
        try await workspace.actions.catalogQuery(CatalogQuery(text: string, limit: 50)).items.map(ItemEntity.init)
    }

    /// Items in the catalog are found by searching; there's no meaningful default list of 200k items.
    public func suggestedEntities() async throws -> [ItemEntity] { [] }
}

// MARK: - Color

/// A BrickLink color, by BrickLink color id.
public struct ColorEntity: AppEntity {
    public static let typeDisplayRepresentation = TypeDisplayRepresentation(
        name: "Color", numericFormat: "\(placeholder: .int) colors")
    public static let defaultQuery = ColorEntityQuery()

    public let id: Int
    @Property(title: "Name") public var name: String
    var rgb: BrickLink.RGBA?

    public init(_ color: BrickLink.Color) {
        id = Int(color.id)
        rgb = color.rgb
        name = color.name
    }

    var reference: ColorReference { .id(UInt32(id)) }

    public var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)", image: rgb.flatMap(Self.swatch).map { DisplayRepresentation.Image(data: $0) })
    }

    /// A round PNG swatch.
    static func swatch(_ rgb: BrickLink.RGBA) -> Data? {
        let size = 64
        guard let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.setFillColor(red: CGFloat(rgb.red) / 255, green: CGFloat(rgb.green) / 255, blue: CGFloat(rgb.blue) / 255, alpha: 1)
        context.fillEllipse(in: CGRect(x: 2, y: 2, width: size - 4, height: size - 4))
        context.setStrokeColor(gray: 0.5, alpha: 0.5)
        context.setLineWidth(2)
        context.strokeEllipse(in: CGRect(x: 2, y: 2, width: size - 4, height: size - 4))
        guard let image = context.makeImage() else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}

/// About 200 colors: small enough to list them all, so Shortcuts can filter them itself.
public struct ColorEntityQuery: EnumerableEntityQuery {
    @Dependency private var workspace: Workspace

    public init() {}

    @MainActor
    public func entities(for identifiers: [Int]) async throws -> [ColorEntity] {
        let db = try await workspace.actions.catalog()
        return identifiers.compactMap { db.color(id: UInt32($0)).map(ColorEntity.init) }
    }

    @MainActor
    public func allEntities() async throws -> [ColorEntity] {
        try await workspace.actions.catalog().colors.sorted(by: .name).map(ColorEntity.init)
    }

    @MainActor
    public func suggestedEntities() async throws -> [ColorEntity] {
        try await workspace.actions.catalog().colors.sorted(by: .popularity).prefix(20).map(ColorEntity.init)
    }
}

// MARK: - Inventory

/// An inventory: a library file, a recent file or a BrickLink working copy. Its id is
/// `InventoryID.description`; renaming a library file changes it.
public struct InventoryEntity: IndexedEntity {
    public static let typeDisplayRepresentation = TypeDisplayRepresentation(
        name: "Inventory", numericFormat: "\(placeholder: .int) inventories")
    public static let defaultQuery = InventoryEntityQuery()

    public let id: String
    @Property(title: "Name") public var title: String
    var kind: InventorySummary.Kind

    public init(_ summary: InventorySummary) {
        id = summary.id
        kind = summary.kind
        title = summary.title
    }

    var inventoryID: InventoryID {
        get throws { guard let id = InventoryID(id) else { throw ActionError.inventoryNotFound(id) }; return id }
    }

    public var displayRepresentation: DisplayRepresentation {
        switch kind {
        case .library: DisplayRepresentation(title: "\(title)", image: .init(systemName: "shippingbox"))
        case .recent: DisplayRepresentation(title: "\(title)", subtitle: "Recent File", image: .init(systemName: "doc"))
        case .brickLink: DisplayRepresentation(title: "\(title)", subtitle: "BrickLink", image: .init(systemName: "storefront"))
        }
    }
}

public struct InventoryEntityQuery: EnumerableEntityQuery, IndexedEntityQuery {
    @Dependency private var workspace: Workspace

    public init() {}

    @MainActor
    public func entities(for identifiers: [String]) async throws -> [InventoryEntity] {
        let wanted = Set(identifiers)
        return await workspace.actions.listInventories().filter { wanted.contains($0.id) }.map(InventoryEntity.init)
    }

    @MainActor
    public func allEntities() async throws -> [InventoryEntity] {
        await workspace.actions.listInventories().map(InventoryEntity.init)
    }

    public func reindexEntities(for identifiers: [String], indexDescription: CSSearchableIndexDescription) async throws {
        try await CSSearchableIndex.default().indexAppEntities(entities(for: identifiers))
    }

    public func reindexAllEntities(indexDescription: CSSearchableIndexDescription) async throws {
        await workspace.updateSpotlightIndex()
    }
}

// MARK: - Order

/// A BrickLink order (received or placed) from the downloaded orders, by BrickLink order number.
public struct OrderEntity: AppEntity {
    public static let typeDisplayRepresentation = TypeDisplayRepresentation(
        name: "Order", numericFormat: "\(placeholder: .int) orders")
    public static let defaultQuery = OrderEntityQuery()

    public let id: String
    /// The buyer of a received order, the seller of a placed one.
    @Property(title: "Buyer or Seller") public var otherParty: String
    @Property(title: "Status") public var status: String
    @Property(title: "Date") public var date: Date
    @Property(title: "Total") public var total: IntentCurrencyAmount
    @Property(title: "Lots") public var lotCount: Int
    @Property(title: "Items") public var itemCount: Int
    var kind: BrickLink.Order.Kind

    public init(_ order: BrickLink.Order) {
        id = order.id
        kind = order.kind
        otherParty = order.otherParty
        status = order.status.localizedName
        date = order.date.date()
        total = IntentCurrencyAmount(amount: Decimal(order.grandTotal), currencyCode: order.currencyCode.isEmpty ? "USD" : order.currencyCode)
        lotCount = order.lotCount
        itemCount = order.itemCount
    }

    public var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "Order #\(id)", subtitle: "\(otherParty) · \(status)",
                              image: .init(systemName: kind == .received ? "shippingbox" : "bag"))
    }
}

public struct OrderEntityQuery: EntityStringQuery {
    @Dependency private var workspace: Workspace

    public init() {}

    @MainActor
    private func orders() async -> [BrickLink.Order] {
        await workspace.account.start()
        return workspace.account.orders()
    }

    @MainActor
    public func entities(for identifiers: [String]) async throws -> [OrderEntity] {
        let wanted = Set(identifiers)
        return await orders().filter { wanted.contains($0.id) }.map(OrderEntity.init)
    }

    /// By order number or the buyer's/seller's name.
    @MainActor
    public func entities(matching string: String) async throws -> [OrderEntity] {
        let text = string.trimmingCharacters(in: .whitespaces).trimmingPrefix("#")
        return await orders().filter { $0.id.contains(text) || $0.otherParty.localizedStandardContains(text) }.map(OrderEntity.init)
    }

    /// The newest orders.
    @MainActor
    public func suggestedEntities() async throws -> [OrderEntity] {
        await orders().prefix(20).map(OrderEntity.init)
    }
}

// MARK: - Enums

/// BrickLink item types. Raw values are BrickLink's type letters (persisted in shortcuts: append only).
public enum ItemTypeOption: String, AppEnum {
    case part = "P", set = "S", minifig = "M", book = "B", gear = "G", catalog = "C", instruction = "I", originalBox = "O"

    public static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Item Type")
    public static let caseDisplayRepresentations: [ItemTypeOption: DisplayRepresentation] = [
        .part: "Part", .set: "Set", .minifig: "Minifigure", .book: "Book", .gear: "Gear",
        .catalog: "Catalog", .instruction: "Instructions", .originalBox: "Original Box",
    ]
}

public enum ConditionOption: String, AppEnum {
    case new, used

    public static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Condition")
    public static let caseDisplayRepresentations: [ConditionOption: DisplayRepresentation] = [.new: "New", .used: "Used"]

    var condition: BrickLink.Condition { self == .new ? .new : .used }
}

/// What happens to a set's extra parts when parting it out.
public enum ExtraPartsOption: String, AppEnum {
    case include, extra, exclude

    public static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Extra Parts")
    public static let caseDisplayRepresentations: [ExtraPartsOption: DisplayRepresentation] = [
        .include: "Include as Normal Lots", .extra: "Mark as Extra", .exclude: "Leave Out",
    ]

    var status: BrickLink.Status {
        switch self { case .include: .include; case .extra: .extra; case .exclude: .exclude }
    }
}

public enum PriceGuidePeriodOption: String, AppEnum {
    case lastSixMonths, current

    public static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Price Guide Period")
    public static let caseDisplayRepresentations: [PriceGuidePeriodOption: DisplayRepresentation] = [
        .lastSixMonths: "Last 6 Months Sales", .current: "Current Listings",
    ]

    var time: BrickLink.PriceGuide.Time { self == .lastSixMonths ? .recentSales : .current }
}

public enum PriceOption: String, AppEnum {
    case lowest, average, quantityAverage, highest

    public static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Price")
    public static let caseDisplayRepresentations: [PriceOption: DisplayRepresentation] = [
        .lowest: "Lowest", .average: "Average", .quantityAverage: "Quantity Average", .highest: "Highest",
    ]

    var priceType: BrickLink.PriceGuide.PriceType {
        switch self { case .lowest: .lowest; case .average: .average; case .quantityAverage: .quantityAverage; case .highest: .highest }
    }
}
