import AppIntents
import CoreSpotlight
import Foundation
import UniformTypeIdentifiers

// Each intent validates everything before it changes anything, so a restart (e.g. asking for a
// missing color) never repeats an edit. All of them call `WorkspaceActions`, like the MCP server.

// MARK: - Catalog

public struct SearchCatalogIntent: AppIntent {
    public static let title: LocalizedStringResource = "Search Catalog"
    public static let description = IntentDescription(
        "Finds items in the BrickLink catalog by ID, name words or the part color code printed on a part.",
        categoryName: "Catalog")
    public static var supportedModes: IntentModes { .background }

    @Parameter(title: "Search Text") public var text: String
    @Parameter(title: "Item Type") public var itemType: ItemTypeOption?
    @Parameter(title: "Color", description: "Only items that exist in this color.") public var color: ColorEntity?

    @Dependency private var workspace: Workspace

    public init() {}

    public static var parameterSummary: some ParameterSummary {
        Summary("Search the catalog for \(\.$text)") {
            \.$itemType
            \.$color
        }
    }

    @MainActor
    public func perform() async throws -> some ReturnsValue<[ItemEntity]> {
        let query = CatalogQuery(text: text, itemType: itemType?.rawValue, color: color?.reference, limit: 50)
        return .result(value: try await workspace.actions.catalogQuery(query).items.map(ItemEntity.init))
    }
}

public struct GetPriceGuideIntent: AppIntent {
    public static let title: LocalizedStringResource = "Get Price Guide"
    public static let description = IntentDescription(
        "Gets a BrickLink price guide price for an item, in US dollars.", categoryName: "Catalog")
    public static var supportedModes: IntentModes { .background }

    @Parameter(title: "Item") public var item: ItemEntity
    @Parameter(title: "Color") public var color: ColorEntity?
    @Parameter(title: "Condition", default: .new) public var condition: ConditionOption
    @Parameter(title: "Period", default: .lastSixMonths) public var period: PriceGuidePeriodOption
    @Parameter(title: "Price", default: .average) public var price: PriceOption

    @Dependency private var workspace: Workspace

    public init() {}

    public static var parameterSummary: some ParameterSummary {
        Summary("Get the \(\.$price) price of \(\.$item) in \(\.$color)") {
            \.$condition
            \.$period
        }
    }

    @MainActor
    public func perform() async throws -> some ReturnsValue<Double> & ProvidesDialog {
        let actions = workspace.actions
        guard let catalogItem = try await actions.catalogItems([item.id]).first else {
            throw ActionError.itemNotFound(id: item.itemID, itemType: item.itemType)
        }
        if catalogItem.itemType?.hasColors == true, color == nil {
            throw $color.needsValueError("Which color?")
        }
        let result = try await actions.priceGuides([PriceGuideRequest(item: item.reference, color: color?.reference)])[0]
        guard let guide = result.priceGuide else {
            throw IntentMessage(text: result.error ?? "")
        }
        let stats = guide[period.time, condition.condition]
        let value = stats[price.priceType]
        let amount = value.formatted(.currency(code: "USD"))
        return .result(value: value, dialog: stats.isEmpty
            ? "There’s no price guide data for \(item.name) in this condition."
            : "\(amount), from \(stats.lots) lots of \(stats.quantity) items.")
    }
}

// MARK: - Inventories

public struct OpenInventoryIntent: OpenIntent {
    public static let title: LocalizedStringResource = "Open Inventory"
    public static let description = IntentDescription("Opens an inventory in BrickStore.", categoryName: "Inventories")
    public static var supportedModes: IntentModes { .foreground }

    @Parameter(title: "Inventory") public var target: InventoryEntity

    @Dependency private var workspace: Workspace

    public init() {}

    public init(target: InventoryEntity) {
        self.target = target
    }

    @MainActor
    public func perform() async throws -> some IntentResult {
        try await workspace.actions.showInventory(target.inventoryID)
        return .result()
    }
}

public struct CreateInventoryIntent: AppIntent {
    public static let title: LocalizedStringResource = "Create Inventory"
    public static let description = IntentDescription("Creates an empty inventory in the library.", categoryName: "Inventories")
    public static var supportedModes: IntentModes { .background }

    @Parameter(title: "Name") public var name: String

    @Dependency private var workspace: Workspace

    public init() {}

    public static var parameterSummary: some ParameterSummary {
        Summary("Create an inventory named \(\.$name)")
    }

    @MainActor
    public func perform() async throws -> some ReturnsValue<InventoryEntity> {
        let entity = InventoryEntity(try await workspace.actions.createInventory(named: name))
        try? await CSSearchableIndex.default().indexAppEntities([entity])
        return .result(value: entity)
    }
}

public struct AddLotIntent: AppIntent {
    public static let title: LocalizedStringResource = "Add Lot"
    public static let description = IntentDescription(
        "Adds a lot of a catalog item to an inventory. Prices are in the inventory’s currency.", categoryName: "Inventories")
    public static var supportedModes: IntentModes { .background }

    @Parameter(title: "Inventory") public var inventory: InventoryEntity
    @Parameter(title: "Item") public var item: ItemEntity
    @Parameter(title: "Color") public var color: ColorEntity?
    @Parameter(title: "Quantity", default: 1, inclusiveRange: (-9_999_999, 9_999_999)) public var quantity: Int
    @Parameter(title: "Condition", default: .new) public var condition: ConditionOption
    @Parameter(title: "Price", inclusiveRange: (0, 99_999)) public var price: Double?

    @Dependency private var workspace: Workspace

    public init() {}

    public static var parameterSummary: some ParameterSummary {
        Summary("Add \(\.$quantity) \(\.$item) in \(\.$color) to \(\.$inventory)") {
            \.$condition
            \.$price
        }
    }

    @MainActor
    public func perform() async throws -> some ReturnsValue<InventoryEntity> & ProvidesDialog {
        let actions = workspace.actions
        guard let catalogItem = try await actions.catalogItems([item.id]).first else {
            throw ActionError.itemNotFound(id: item.itemID, itemType: item.itemType)
        }
        if catalogItem.itemType?.hasColors == true, color == nil {
            throw $color.needsValueError("Which color?")
        }
        let id = try inventory.inventoryID
        let values = LotChanges(color: color?.reference, condition: condition.condition, quantity: quantity, price: price)
        let result = try await actions.addLots([NewLot(item: item.reference, values: values)], to: id)
        let lot = result.lots.first
        return .result(value: InventoryEntity(result.inventory),
                       dialog: "Added \(quantity) × \(lot?.itemName ?? item.name) to \(result.inventory.title).")
    }
}

public struct PartOutItemIntent: AppIntent {
    public static let title: LocalizedStringResource = "Part Out Item"
    public static let description = IntentDescription(
        "Creates an inventory with the parts of a set, minifigure or other item.", categoryName: "Inventories")
    public static var supportedModes: IntentModes { .background }

    @Parameter(title: "Item") public var item: ItemEntity
    @Parameter(title: "Quantity", default: 1, inclusiveRange: (1, 9_999)) public var quantity: Int
    @Parameter(title: "Condition", default: .new) public var condition: ConditionOption
    @Parameter(title: "Extra Parts", default: .extra) public var extraParts: ExtraPartsOption

    @Dependency private var workspace: Workspace

    public init() {}

    public static var parameterSummary: some ParameterSummary {
        Summary("Part out \(\.$quantity) \(\.$item)") {
            \.$condition
            \.$extraParts
        }
    }

    @MainActor
    public func perform() async throws -> some ReturnsValue<InventoryEntity> {
        let summary = try await workspace.actions.importPartInventory(item.reference, quantity: quantity,
                                                                      condition: condition.condition, extraParts: extraParts.status)
        let entity = InventoryEntity(summary)
        try? await CSSearchableIndex.default().indexAppEntities([entity])
        return .result(value: entity)
    }
}

public struct ImportBrickLinkXMLIntent: AppIntent {
    public static let title: LocalizedStringResource = "Import BrickLink XML"
    public static let description = IntentDescription(
        "Creates an inventory from a BrickLink XML file (mass upload or wanted list).", categoryName: "Inventories")
    public static var supportedModes: IntentModes { .background }

    @Parameter(title: "File", supportedContentTypes: [.xml]) public var file: IntentFile
    @Parameter(title: "Name", description: "The file’s name if left empty.") public var name: String?

    @Dependency private var workspace: Workspace

    public init() {}

    public static var parameterSummary: some ParameterSummary {
        Summary("Import \(\.$file)") { \.$name }
    }

    @MainActor
    public func perform() async throws -> some ReturnsValue<InventoryEntity> {
        let fallback = (file.filename as NSString).deletingPathExtension
        let title = name?.trimmingCharacters(in: .whitespaces).nilIfEmpty ?? fallback.nilIfEmpty ?? String(localized: "Imported")
        let result = try await workspace.actions.importBrickLinkXML(file.data, named: title)
        let entity = InventoryEntity(result.inventory)
        try? await CSSearchableIndex.default().indexAppEntities([entity])
        return .result(value: entity)
    }
}

public struct ExportBrickLinkXMLIntent: AppIntent {
    public static let title: LocalizedStringResource = "Export BrickLink XML"
    public static let description = IntentDescription(
        "Makes a BrickLink mass upload XML file of an inventory. Excluded and incomplete lots are left out.",
        categoryName: "Inventories")
    public static var supportedModes: IntentModes { .background }

    @Parameter(title: "Inventory") public var inventory: InventoryEntity

    @Dependency private var workspace: Workspace

    public init() {}

    public static var parameterSummary: some ParameterSummary {
        Summary("Export \(\.$inventory) as BrickLink XML")
    }

    @MainActor
    public func perform() async throws -> some ReturnsValue<IntentFile> {
        let export = try await workspace.actions.brickLinkXML(inventory.inventoryID)
        let fileName = inventory.title.replacing("/", with: "-").replacing(":", with: "-") + ".xml"
        return .result(value: IntentFile(data: Data(export.xml.utf8), filename: fileName, type: .xml))
    }
}

// MARK: - Helpers

/// A failure message that is already worded for people (e.g. a per-item price guide error).
struct IntentMessage: Error, CustomLocalizedStringResourceConvertible {
    var text: String
    var localizedStringResource: LocalizedStringResource { "\(text)" }
}

extension String {
    fileprivate var nilIfEmpty: String? { isEmpty ? nil : self }
}
