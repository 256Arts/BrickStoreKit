import Foundation
import Testing
@testable import BrickCore
@testable import BrickInventoryTools
@testable import BrickStoreKit

/// A fresh folder per test, removed afterwards.
final class TemporaryFolder {
    let url = FileManager.default.temporaryDirectory.appending(path: "BrickStoreKitTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    init() throws { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
    deinit { try? FileManager.default.removeItem(at: url) }
}

@MainActor @Suite struct LibraryTests {
    @Test func uniqueNames() {
        #expect(Library.uniqueFileName(base: "Untitled", taken: []) == "Untitled.bsx")
        #expect(Library.uniqueFileName(base: "Untitled", taken: ["untitled.bsx", "untitled 2.bsx"]) == "Untitled 3.bsx")
    }

    @Test func rejectsInvalidNames() throws {
        for name in ["", "  ", "a/b", "a:b", ".hidden"] {
            #expect(throws: Library.LibraryError.self) { try Library.validated(name) }
        }
        #expect(try Library.validated("  Sets ") == "Sets")
    }

    @Test func createRenameDelete() async throws {
        let folder = try TemporaryFolder()
        let library = Library(folderURL: folder.url)
        await library.start()
        #expect(library.items.isEmpty)

        let first = try await library.create(named: "Parts", data: Data("a".utf8))
        let second = try await library.create(named: "Parts", data: Data("b".utf8))
        #expect(first.fileName == "Parts.bsx")
        #expect(second.fileName == "Parts 2.bsx")
        #expect(library.items.map(\.name) == ["Parts", "Parts 2"])

        await #expect(throws: Library.LibraryError.self) { try await library.rename(second, to: "parts") }
        let renamed = try await library.rename(second, to: "Minifigs")
        #expect(renamed.id == .library("Minifigs.bsx"))
        #expect(try Data(contentsOf: renamed.url) == Data("b".utf8))
        let recased = try await library.rename(first, to: "parts")
        #expect(recased.fileName == "parts.bsx")

        try await library.delete(renamed)
        library.refresh()
        #expect(library.items.map(\.fileName) == ["parts.bsx"])
        #expect(library.fileName(for: recased.url) == "parts.bsx")
        #expect(library.fileName(for: folder.url.appending(path: "sub/x.bsx")) == nil)
    }
}

@MainActor @Suite struct InventoryDocumentTests {
    func openFixture(_ name: String, in folder: TemporaryFolder) async throws -> InventoryDocument {
        let url = folder.url.appending(path: name)
        try fixture(name).write(to: url)
        let document = InventoryDocument(id: .library(name), fileURL: url)
        document.autosaveDelay = nil
        // Without a running event loop, every edit would land in one event group.
        document.undoManager.groupsByEvent = false
        await document.load(catalog: nil)
        return document
    }

    @Test func undoAndRedoRestoreSnapshots() async throws {
        let folder = try TemporaryFolder()
        let document = try await openFixture("imported.bsx", in: folder)
        #expect(document.state == .ready)
        let original = document.inventory.lots
        #expect(!original.isEmpty)
        #expect(!document.canUndo)

        document.modify("Delete Lot") { $0.lots.removeFirst() }
        #expect(document.inventory.lots.count == original.count - 1)
        #expect(document.hasUnsavedChanges)
        #expect(document.canUndo)
        #expect(document.undoActionName == "Delete Lot")

        document.modify("Change Quantity") { $0.lots[0].quantity += 5 }
        document.undo()
        #expect(document.inventory.lots.count == original.count - 1)
        #expect(document.inventory.lots[0].quantity == original[1].quantity)
        #expect(document.canRedo)
        #expect(document.redoActionName == "Change Quantity")

        document.undo()
        #expect(document.inventory.lots.map(\.id) == original.map(\.id))
        #expect(!document.canUndo)

        document.redo()
        document.redo()
        #expect(document.inventory.lots[0].quantity == original[1].quantity + 5)
        #expect(!document.canRedo)
    }

    @Test func savesAndReloads() async throws {
        let folder = try TemporaryFolder()
        let document = try await openFixture("edited.bsx", in: folder)
        document.modify("Change Remarks") { $0.lots[0].remarks = "Saved" }
        await document.save()
        #expect(!document.hasUnsavedChanges)
        #expect(document.saveError == nil)

        let reopened = InventoryDocument(id: document.id, fileURL: document.fileURL)
        await reopened.load(catalog: nil)
        #expect(reopened.inventory.lots.count == document.inventory.lots.count)
        #expect(reopened.inventory.lots[0].remarks == "Saved")
    }

    @Test func unreadableFileFails() async throws {
        let folder = try TemporaryFolder()
        let url = folder.url.appending(path: "bad.bsx")
        try Data("<html/>".utf8).write(to: url)
        let document = InventoryDocument(id: .library("bad.bsx"), fileURL: url)
        await document.load(catalog: nil)
        guard case .failed = document.state else { Issue.record("expected failure"); return }
        document.modify("Nothing") { $0.lots = [] }
        #expect(!document.canUndo)
    }
}

@MainActor @Suite struct WorkspaceTests {
    func makeWorkspace(_ folder: TemporaryFolder) -> (Workspace, UserDefaults) {
        let defaults = UserDefaults(suiteName: "BrickStoreKitTests-\(UUID().uuidString)")!
        let library = Library(folderURL: folder.url.appending(path: "Library"))
        // A catalog store that never finds a catalog, so documents load without one.
        let catalog = CatalogStore(source: BrickStoreCatalogSource(remote: URL(string: "https://invalid.invalid/db")!), directory: folder.url.appending(path: "DB"))
        return (Workspace(catalog: catalog, library: library, recents: RecentFiles(defaults: defaults),
                           account: BrickLinkAccount(credentials: BrickLink.InMemoryCredentialStore(), orderCacheURL: nil)), defaults)
    }

    @Test func libraryInventoriesAndRecents() async throws {
        let folder = try TemporaryFolder()
        let (workspace, defaults) = makeWorkspace(folder)
        await workspace.library.start()

        let id = try await workspace.newInventory(named: "Untitled")
        #expect(id == .library("Untitled.bsx"))
        #expect(try workspace.open(workspace.library.url(forFileName: "Untitled.bsx")!) == id)

        // Renaming keeps the open document (and its undo history), under the new id.
        let document = try #require(workspace.document(for: id))
        let renamed = try await workspace.rename(id, to: "Store")
        #expect(renamed == .library("Store.bsx"))
        #expect(workspace.document(for: renamed) === document)
        #expect(document.title == "Store")

        // Files outside the library open in place and become recents.
        let outside = folder.url.appending(path: "Order.bsx")
        try fixture("imported.bsx").write(to: outside)
        let recent = try workspace.open(outside)
        #expect(try workspace.open(outside) == recent)
        #expect(workspace.recents.entries.count == 1)
        #expect(workspace.title(for: recent) == "Order")
        #expect(RecentFiles(defaults: defaults).entries.map(\.id) == workspace.recents.entries.map(\.id))
        guard case let .recent(uuid) = recent else { Issue.record("expected a recent"); return }
        #expect(try workspace.recents.url(for: uuid).standardizedFileURL == outside.standardizedFileURL)

        try await workspace.delete(recent)
        #expect(workspace.recents.entries.isEmpty)
        #expect(FileManager.default.fileExists(atPath: outside.path(percentEncoded: false)))
        try await workspace.delete(renamed)
        #expect(workspace.library.items.isEmpty)
    }

    @Test func duplicateKeepsEditsUnderACopyName() async throws {
        let folder = try TemporaryFolder()
        let (workspace, _) = makeWorkspace(folder)
        let id = try await workspace.newInventory(named: "Parts")
        let document = try #require(workspace.document(for: id))
        // The workspace's own load waits for a catalog that never loads here.
        await document.load(catalog: nil)
        var lot = BrickLink.Lot()
        lot.incomplete = incomplete("3001")
        lot.quantity = 3
        document.modify("Add") { $0.lots = [lot] }

        let copy = try await workspace.duplicate(id)
        #expect(copy == .library("Parts copy.bsx"))
        #expect(try await workspace.duplicate(id) == .library("Parts copy 2.bsx"))
        let url = try #require(workspace.library.url(forFileName: "Parts copy.bsx"))
        let duplicated = try BrickLink.Inventory(bsx: Data(contentsOf: url), catalog: nil)
        #expect(duplicated.lots.map(\.quantity) == [3])
    }
}

@Suite struct ImportFormatTests {
    @Test func formatsFromExtensionsAndText() {
        #expect(BrickLink.ImportFormat(url: URL(filePath: "/a/Order.bsx")) == .bsx)
        #expect(BrickLink.ImportFormat(url: URL(filePath: "/a/Upload.xml")) == .brickLinkXML)
        #expect(BrickLink.ImportFormat(url: URL(filePath: "/a/Parts.csv")) == .delimitedText)
        #expect(BrickLink.ImportFormat(url: URL(filePath: "/a/Parts.tsv")) == .delimitedText)
        #expect(BrickLink.ImportFormat(url: URL(filePath: "/a/Photo.png")) == nil)
        #expect(BrickLink.ImportFormat(text: "  <INVENTORY><ITEM/></INVENTORY>") == .brickLinkXML)
        #expect(BrickLink.ImportFormat(text: "<?xml version=\"1.0\"?><BrickStoreXML>") == .bsx)
        #expect(BrickLink.ImportFormat(text: "Part\tColor\tQty\n3001\t5\t2") == .delimitedText)
    }

    @Test func csvExportOpensAgain() throws {
        var lot = BrickLink.Lot()
        lot.incomplete = incomplete("3001", color: 5)
        lot.quantity = 12
        lot.price = 0.125
        lot.condition = .used
        lot.remarks = "Bin \"A\", left"
        let csv = BrickLink.Inventory(lots: [lot]).csv()
        let imported = try BrickLink.importInventory(Data(csv.utf8), format: .delimitedText, catalog: nil)
        let back = try #require(imported.lots.first)
        #expect(imported.lots.count == 1)
        #expect(back.itemID == "3001")
        #expect(back.colorID == 5)
        #expect(back.quantity == 12)
        #expect(back.price == 0.125)
        #expect(back.condition == .used)
        #expect(back.remarks == "Bin \"A\", left")
    }
}

private func incomplete(_ itemID: String, color: UInt32 = 0) -> BrickLink.Incomplete {
    var incomplete = BrickLink.Incomplete()
    incomplete.itemID = itemID
    incomplete.itemTypeID = "P"
    incomplete.colorID = color
    return incomplete
}
