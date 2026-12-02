import Foundation

/// The one action layer behind App Intents and the Mac MCP server (BrickStore's `mcpapi.cpp` tools):
/// catalog search, schema and price guides; listing, reading, creating, opening, saving, editing,
/// importing and exporting inventories. Every surface calls these, so behaviour and validation
/// match everywhere. Edits go through `InventoryDocument.apply(_:)` (one undo step each, validated
/// before anything changes).
///
/// Lots are addressed by *row*: their position in the inventory's (unsorted) lot order, as returned
/// by `readLots`. Removing lots shifts the rows after them.
@MainActor
public struct WorkspaceActions {
    public let workspace: Workspace
    /// How long a price guide lookup waits for BrickLink before reporting "still fetching".
    public var priceGuideTimeout: Duration = .seconds(20)

    public init(workspace: Workspace) {
        self.workspace = workspace
    }

    public nonisolated static let maxCatalogResults = 200
    public nonisolated static let maxLotsPerRead = 500

    /// Starts what the actions need — the catalog and the library — without the rest of
    /// `Workspace.start()` (account, exchange rates), which the app does anyway.
    func prepare() async {
        workspace.database.start()
        await workspace.library.start()
    }

    func database() async throws(ActionError) -> BrickLink.Database {
        await prepare()
        guard let database = await workspace.loadedDatabase() else { throw .catalogUnavailable }
        return database
    }
}

extension Workspace {
    /// The shared action layer (App Intents, MCP).
    public var actions: WorkspaceActions { WorkspaceActions(workspace: self) }
}

// MARK: - Errors

/// Why an action failed, worded for people (Siri, Shortcuts) and language models (MCP) alike.
public enum ActionError: Error, Hashable, Sendable, LocalizedError, CustomLocalizedStringResourceConvertible {
    case catalogUnavailable
    case unknownItemType(String)
    case unknownCategory(String)
    case unknownColor(String)
    case unknownRelationship(String)
    case itemNotFound(id: String, itemType: String)
    /// Items of this type come in colors: say which.
    case colorRequired(itemID: String)
    case noPartInventory(itemID: String)
    case pictureUnavailable(itemID: String)
    case inventoryNotFound(String)
    case inventoryUnavailable(title: String, reason: String)
    case invalidRow(Int)
    case duplicateRow(Int)
    case invalidValue(field: String, value: String)
    /// A required list (lots, edits, rows, items) was empty.
    case nothingSupplied(String)
    case fileInUse(String)
    case readFailed(path: String, reason: String)
    case writeFailed(path: String, reason: String)
    case invalidFile(String)

    public var localizedStringResource: LocalizedStringResource {
        switch self {
        case .catalogUnavailable:
            "The BrickLink catalog isn’t loaded. Check the internet connection and try again."
        case let .unknownItemType(type):
            "There’s no item type “\(type)”. Use a type name such as Part, Set or Minifig, or its letter (P, S, M…)."
        case let .unknownCategory(category):
            "There’s no category matching “\(category)”."
        case let .unknownColor(color):
            "There’s no color matching “\(color)”."
        case let .unknownRelationship(relationship):
            "There’s no relationship type matching “\(relationship)”."
        case let .itemNotFound(id, type):
            "There’s no \(type) with the ID “\(id)”. Search the catalog to find item IDs."
        case let .colorRequired(id):
            "Item “\(id)” comes in different colors. Choose a color."
        case let .noPartInventory(id):
            "Item “\(id)” has no inventory to part out."
        case let .pictureUnavailable(id):
            "BrickLink has no picture of “\(id)” in this color."
        case let .inventoryNotFound(id):
            "There’s no inventory “\(id)”."
        case let .inventoryUnavailable(title, reason):
            "“\(title)” can’t be opened: \(reason)"
        case let .invalidRow(row):
            "There’s no lot in row \(row)."
        case let .duplicateRow(row):
            "Row \(row) is listed more than once."
        case let .invalidValue(field, value):
            "“\(value)” isn’t a valid \(field)."
        case let .nothingSupplied(what):
            "No \(what) supplied."
        case let .fileInUse(path):
            "Another open inventory already uses \(path)."
        case let .readFailed(path, reason):
            "\(path) can’t be read: \(reason)"
        case let .writeFailed(path, reason):
            "\(path) can’t be written: \(reason)"
        case let .invalidFile(reason):
            "The file isn’t a valid inventory: \(reason)"
        }
    }

    public var errorDescription: String? { String(localized: localizedStringResource) }
}

// MARK: - References

/// A catalog item by BrickLink ID and item type.
public struct ItemReference: Hashable, Sendable {
    public var id: String
    /// Type name (`Part`) or letter (`P`); `nil` uses the action's default (usually Part).
    public var itemType: String?

    public init(id: String, itemType: String? = nil) {
        self.id = id
        self.itemType = itemType
    }

    /// An item's reference (`P3001` style ids are split by `ItemEntity`).
    public init(_ item: BrickLink.Item) {
        self.init(id: item.id, itemType: item.itemTypeID.map(String.init))
    }
}

/// A color by BrickLink id or by name (exact, else the first name containing it; case-insensitive).
public enum ColorReference: Hashable, Sendable, ExpressibleByStringLiteral {
    case id(UInt32)
    case name(String)

    public init(stringLiteral value: String) { self = .name(value) }
}

extension BrickLink.Database {
    /// An item type by letter (`p`, `S`) or full name (`minifig`).
    public func itemType(named text: String) -> BrickLink.ItemType? {
        let text = text.trimmingCharacters(in: .whitespaces)
        if text.count == 1, let type = itemType(id: Character(text.uppercased())) { return type }
        return itemTypes.first { $0.name.caseInsensitiveCompare(text) == .orderedSame }
    }

    public func color(_ reference: ColorReference) -> BrickLink.Color? {
        switch reference {
        case let .id(id):
            return color(id: id)
        case let .name(name):
            let name = name.trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { return nil }
            return colors.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
                ?? colors.first { $0.name.localizedCaseInsensitiveContains(name) }
        }
    }

    func resolveItemType(_ text: String?, default defaultType: Character) throws(ActionError) -> BrickLink.ItemType {
        let text = text?.trimmingCharacters(in: .whitespaces) ?? ""
        if text.isEmpty, let type = itemType(id: defaultType) { return type }
        guard let type = itemType(named: text) else { throw .unknownItemType(text) }
        return type
    }

    func resolveItem(_ reference: ItemReference, defaultType: Character = "P") throws(ActionError) -> BrickLink.Item {
        let type = try resolveItemType(reference.itemType, default: defaultType)
        let id = reference.id.trimmingCharacters(in: .whitespaces)
        guard let item = item(typeID: type.id, id: id) else { throw .itemNotFound(id: id, itemType: type.name) }
        return item
    }

    func resolveColor(_ reference: ColorReference) throws(ActionError) -> BrickLink.Color {
        guard let color = color(reference) else {
            switch reference {
            case let .id(id): throw .unknownColor(String(id))
            case let .name(name): throw .unknownColor(name)
            }
        }
        return color
    }

    /// The color for a lot or price guide of `item`: "(Not Applicable)" for colorless item types
    /// (ignoring `reference`), else the referenced color, which is then required.
    func resolveLotColor(_ reference: ColorReference?, for item: BrickLink.Item) throws(ActionError) -> BrickLink.Color {
        guard item.itemType?.hasColors == true else {
            guard let none = color(id: 0) else { throw .unknownColor("0") }
            return none
        }
        guard let reference else { throw .colorRequired(itemID: item.id) }
        return try resolveColor(reference)
    }
}
