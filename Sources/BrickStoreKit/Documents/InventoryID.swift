import Foundation
import UniformTypeIdentifiers

/// Identifies an inventory the app can open, stable across launches (window restoration, recents).
public enum InventoryID: Hashable, Codable, Sendable {
    /// A `.bsx` file in the library folder, by file name.
    case library(String)
    /// A file outside the library, edited in place through a security-scoped bookmark in `RecentFiles`.
    case recent(UUID)
    /// Lots from the BrickLink account, edited in a working copy (`Workspace.download(_:)`).
    case brickLink(BrickLink.Source)
}

extension InventoryID: LosslessStringConvertible {
    /// A stable string form for App Intents entities and the MCP server: `library:Parts.bsx`,
    /// `recent:<UUID>`, `bricklink:store`, `bricklink:order:123`, `bricklink:cart:45`, `bricklink:wantedlist:6`.
    public var description: String {
        switch self {
        case let .library(fileName): "library:\(fileName)"
        case let .recent(uuid): "recent:\(uuid.uuidString)"
        case .brickLink(.store): "bricklink:store"
        case let .brickLink(.order(id)): "bricklink:order:\(id)"
        case let .brickLink(.cart(sellerID)): "bricklink:cart:\(sellerID)"
        case let .brickLink(.wantedList(id)): "bricklink:wantedlist:\(id)"
        case .brickLink(.allWantedLists): "bricklink:wantedlists"
        }
    }

    public init?(_ description: String) {
        let parts = description.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
        switch (parts.first, parts.count) {
        case ("library", 2...):
            let fileName = String(description.dropFirst("library:".count))
            guard !fileName.isEmpty else { return nil }
            self = .library(fileName)
        case ("recent", 2):
            guard let uuid = UUID(uuidString: parts[1]) else { return nil }
            self = .recent(uuid)
        case ("bricklink", 2) where parts[1] == "store":
            self = .brickLink(.store)
        case ("bricklink", 2) where parts[1] == "wantedlists":
            self = .brickLink(.allWantedLists)
        case ("bricklink", 3):
            switch parts[1] {
            case "order" where !parts[2].isEmpty: self = .brickLink(.order(parts[2]))
            case "cart": guard let id = Int(parts[2]) else { return nil }; self = .brickLink(.cart(sellerID: id))
            case "wantedlist": guard let id = Int(parts[2]) else { return nil }; self = .brickLink(.wantedList(id))
            default: return nil
            }
        default:
            return nil
        }
    }
}

extension BrickLink {
    /// Something in the BrickLink account that opens as an inventory.
    public enum Source: Hashable, Codable, Sendable {
        case store
        case order(String)
        case cart(sellerID: Int)
        case wantedList(Int)
        /// Every wanted list's lots in one inventory (lots of the same item are kept apart, one per list).
        case allWantedLists

        /// The working copy's file name.
        var fileName: String {
            switch self {
            case .store: "store.bsx"
            case let .order(id): "order-\(id.filter { $0.isLetter || $0.isNumber }).bsx"
            case let .cart(sellerID): "cart-\(sellerID).bsx"
            case let .wantedList(id): "wantedlist-\(id).bsx"
            case .allWantedLists: "wantedlists.bsx"
            }
        }

        /// The page for it on bricklink.com.
        public var webPage: URL {
            switch self {
            case .store: URL(string: "https://www.bricklink.com/inventory_detail.asp")!
            case let .order(id): WebPage.order(id)
            case let .cart(sellerID): WebPage.cart(sellerID: sellerID)
            case let .wantedList(id): WebPage.wantedList(id)
            case .allWantedLists: URL(string: "https://www.bricklink.com/v2/wanted/list.page")!
            }
        }
    }
}

extension UTType {
    /// BrickStore XML (`.bsx`), declared as an imported type by the app.
    public static let bsx = UTType(importedAs: "de.brickforge.brickstore.bsx", conformingTo: .xml)
}

/// Coordinated file access, so iCloud (and other file presenters) see consistent files and
/// not-yet-downloaded library files are fetched before reading. Blocking: call off the main actor.
enum FileCoordination {
    static func read(_ url: URL) throws -> (data: Data, modified: Date?) {
        var result: Result<(Data, Date?), any Error> = .failure(CocoaError(.fileReadUnknown))
        var error: NSError?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &error) { url in
            result = Result {
                let data = try Data(contentsOf: url)
                return (data, modificationDate(url))
            }
        }
        if let error { throw error }
        return try result.get()
    }

    @discardableResult
    static func write(_ data: Data, to url: URL) throws -> Date? {
        var result: Result<Date?, any Error> = .failure(CocoaError(.fileWriteUnknown))
        var error: NSError?
        NSFileCoordinator().coordinate(writingItemAt: url, options: .forReplacing, error: &error) { url in
            result = Result {
                try data.write(to: url, options: .atomic)
                return modificationDate(url)
            }
        }
        if let error { throw error }
        return try result.get()
    }

    static func move(_ source: URL, to destination: URL) throws {
        var result: Result<Void, any Error> = .success(())
        var error: NSError?
        let coordinator = NSFileCoordinator()
        coordinator.coordinate(writingItemAt: source, options: .forMoving,
                               writingItemAt: destination, options: .forReplacing, error: &error) { from, to in
            result = Result {
                let fileManager = FileManager.default
                // A case-only rename on a case-insensitive volume: the destination "exists".
                let caseOnly = from.path(percentEncoded: false).lowercased() == to.path(percentEncoded: false).lowercased()
                guard caseOnly || !fileManager.fileExists(atPath: to.path(percentEncoded: false)) else {
                    throw CocoaError(.fileWriteFileExists, userInfo: [NSFilePathErrorKey: to.path(percentEncoded: false)])
                }
                coordinator.item(at: from, willMoveTo: to)
                if caseOnly {
                    let temporary = from.deletingLastPathComponent().appending(path: ".\(UUID().uuidString).\(from.pathExtension)")
                    try fileManager.moveItem(at: from, to: temporary)
                    try fileManager.moveItem(at: temporary, to: to)
                } else {
                    try fileManager.moveItem(at: from, to: to)
                }
                coordinator.item(at: from, didMoveTo: to)
            }
        }
        if let error { throw error }
        try result.get()
    }

    /// Moves the file to the Trash (Recently Deleted in Files) where possible, else deletes it.
    static func delete(_ url: URL) throws {
        var result: Result<Void, any Error> = .success(())
        var error: NSError?
        NSFileCoordinator().coordinate(writingItemAt: url, options: .forDeleting, error: &error) { url in
            result = Result {
                do {
                    try FileManager.default.trashItem(at: url, resultingItemURL: nil)
                } catch {
                    try FileManager.default.removeItem(at: url)
                }
            }
        }
        if let error { throw error }
        try result.get()
    }

    static func modificationDate(_ url: URL) -> Date? {
        try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }
}
