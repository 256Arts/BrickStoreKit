import Foundation
import Observation

/// An open inventory: the lots, their undo history and the file they autosave to.
///
/// Each document owns its `UndoManager`, so switching between inventories in one window keeps every
/// history separate. Edits go through `modify(_:_:)`, which registers the undo step.
@MainActor @Observable
public final class InventoryDocument {
    public enum State: Equatable, Sendable {
        case loading
        case ready
        case failed(String)
    }

    public internal(set) var id: InventoryID
    public private(set) var fileURL: URL
    public private(set) var state = State.loading
    public private(set) var inventory = BrickLink.Inventory()
    /// Lots that couldn't be resolved, or were fixed via the catalog changelog, when loading.
    public private(set) var parseReport = BrickLink.ParseReport()
    public private(set) var hasUnsavedChanges = false
    public private(set) var saveError: String?
    /// Bumped whenever `inventory` changes (edits, undo/redo, reloads), so views can cache derived data.
    public private(set) var revision = 0

    /// Changed and added lots (the Upload badge, subtitle and sidebar). Cached per revision: it compares
    /// every lot with its base, and views read it on every redraw (each keystroke while filtering).
    public var lotChanges: BrickLink.Inventory.ChangeCounts {
        if let cached = lotChangesCache, cached.revision == revision { return cached.counts }
        let counts = BrickLink.Inventory.ChangeCounts(inventory)
        lotChangesCache = (revision, counts)
        return counts
    }

    @ObservationIgnored private var lotChangesCache: (revision: Int, counts: BrickLink.Inventory.ChangeCounts)?

    public let undoManager = UndoManager()
    // Mirrors of the undo stack, so menus and toolbars update (UndoManager isn't observable).
    public private(set) var canUndo = false
    public private(set) var canRedo = false
    public private(set) var undoActionName = ""
    public private(set) var redoActionName = ""

    /// Delay between the last edit and the autosave; `nil` disables autosaving (tests).
    @ObservationIgnored public var autosaveDelay: Duration? = .seconds(2)
    /// Supplies the catalog's changelog id when saving (see `bsxData(changelogID:)`).
    @ObservationIgnored var changelogID: @MainActor () -> UInt32 = { 0 }

    @ObservationIgnored private var changeCount = 0
    @ObservationIgnored private var savedChangeCount = 0
    /// The file's modification date after our last read or write, to recognise outside changes.
    @ObservationIgnored private(set) var fileModificationDate: Date?
    @ObservationIgnored private var autosaveTask: Task<Void, Never>?
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var observers: [any NSObjectProtocol] = []
    @ObservationIgnored private let isSecurityScoped: Bool

    /// The purpose of a file that records none, instead of inferring it (BrickLink working copies
    /// downloaded before purposes existed).
    @ObservationIgnored public internal(set) var defaultPurpose: BrickLink.InventoryPurpose?

    /// Replaces the file name as the title (BrickLink working copies: "Order 1234 (buyer)").
    public internal(set) var customTitle: String?

    public var title: String { customTitle ?? fileURL.deletingPathExtension().lastPathComponent }

    /// What the inventory is for (shortcut for `inventory.purpose`).
    public var purpose: BrickLink.InventoryPurpose { inventory.purpose }

    /// Changes what the inventory is for, as an undoable edit. BrickLink inventories keep the purpose
    /// of their source.
    public func setPurpose(_ purpose: BrickLink.InventoryPurpose) {
        guard purpose != inventory.purpose || inventory.recordedPurpose == nil, defaultPurpose == nil else { return }
        modify(String(localized: "Change Purpose")) { $0.purpose = purpose }
    }

    /// Whether the user can change the purpose (BrickLink inventories take theirs from the source).
    public var canChangePurpose: Bool { defaultPurpose == nil }

    /// - Parameter securityScoped: `fileURL` came from a bookmark or the system (outside the
    ///   sandbox); access is held until `close()`.
    public init(id: InventoryID, fileURL: URL, securityScoped: Bool = false) {
        self.id = id
        self.fileURL = fileURL
        self.isSecurityScoped = securityScoped && fileURL.startAccessingSecurityScopedResource()
        undoManager.levelsOfUndo = 100
        let names: [Notification.Name] = [.NSUndoManagerDidCloseUndoGroup, .NSUndoManagerDidUndoChange,
                                          .NSUndoManagerDidRedoChange]
        observers = names.map { name in
            NotificationCenter.default.addObserver(forName: name, object: undoManager, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateUndoState() }
            }
        }
    }

    isolated deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
        autosaveTask?.cancel()
        if isSecurityScoped { fileURL.stopAccessingSecurityScopedResource() }
    }

    // MARK: Loading

    /// Reads the file. Reloading drops the undo history (the old steps no longer apply).
    public func load(database: BrickLink.Database?) async {
        let url = fileURL
        do {
            let (inventory, report, modified) = try await Task.detached {
                let (data, modified) = try FileCoordination.read(url)
                var report = BrickLink.ParseReport()
                var inventory = try BrickLink.Inventory(bsx: data, database: database, creationDate: modified, report: &report)
                inventory.fileURL = url
                return (inventory, report, modified)
            }.value
            self.inventory = inventory
            if inventory.recordedPurpose == nil, let defaultPurpose { self.inventory.recordedPurpose = defaultPurpose }
            parseReport = report
            fileModificationDate = modified
            changeCount = 0
            savedChangeCount = 0
            hasUnsavedChanges = false
            undoManager.removeAllActions()
            updateUndoState()
            revision += 1
            state = .ready
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    // MARK: Editing

    /// Applies an edit as one undoable step named `actionName` (shown as "Undo <actionName>").
    public func modify(_ actionName: String, _ change: (inout BrickLink.Inventory) -> Void) {
        guard state == .ready else { return }
        let before = inventory
        change(&inventory)
        undoManager.beginUndoGrouping()
        registerUndo(restoring: before, actionName: actionName)
        undoManager.endUndoGrouping()
        contentDidChange()
    }

    /// Restoring a snapshot is cheap: lots are values and the array is copy-on-write.
    private func registerUndo(restoring snapshot: BrickLink.Inventory, actionName: String) {
        undoManager.registerUndo(withTarget: self) { document in
            MainActor.assumeIsolated {
                let current = document.inventory
                document.inventory = snapshot
                // Registered while undoing, so it lands on the redo stack (and vice versa).
                document.registerUndo(restoring: current, actionName: actionName)
                document.contentDidChange()
            }
        }
        undoManager.setActionName(actionName)
    }

    public func undo() { if undoManager.canUndo { undoManager.undo() } }
    public func redo() { if undoManager.canRedo { undoManager.redo() } }

    private func updateUndoState() {
        canUndo = undoManager.canUndo
        canRedo = undoManager.canRedo
        undoActionName = undoManager.undoActionName
        redoActionName = undoManager.redoActionName
    }

    private func contentDidChange() {
        revision += 1
        changeCount += 1
        hasUnsavedChanges = changeCount != savedChangeCount
        scheduleAutosave()
    }

    // MARK: Saving

    private func scheduleAutosave() {
        autosaveTask?.cancel()
        guard let delay = autosaveDelay, hasUnsavedChanges else { return }
        autosaveTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            await self?.save()
        }
    }

    /// Writes unsaved changes (autosave calls this; also call it on Save, close and backgrounding).
    public func save() async {
        // Serialise saves so an older write can't land after a newer one.
        while let saveTask { await saveTask.value }
        guard hasUnsavedChanges, state == .ready else { return }
        autosaveTask?.cancel()
        let generation = changeCount
        let data = inventory.bsxData(changelogID: changelogID())
        let url = fileURL
        let task = Task {
            do {
                let modified = try await Task.detached { try FileCoordination.write(data, to: url) }.value
                fileModificationDate = modified
                savedChangeCount = generation
                hasUnsavedChanges = changeCount != savedChangeCount
                saveError = nil
            } catch {
                saveError = error.localizedDescription
            }
        }
        saveTask = task
        await task.value
        saveTask = nil
    }

    /// Writes unsaved changes immediately, blocking — only for when the app is about to quit.
    public func saveNow() {
        guard hasUnsavedChanges, state == .ready else { return }
        autosaveTask?.cancel()
        do {
            fileModificationDate = try FileCoordination.write(bsxData(), to: fileURL)
            savedChangeCount = changeCount
            hasUnsavedChanges = false
        } catch {
            saveError = error.localizedDescription
        }
    }

    /// The catalog changelog id `.bsx` data is written with (for subsets of the lots, see `BrickLink.Inventory.bsxData(changelogID:)`).
    public var currentChangelogID: UInt32 { changelogID() }

    /// The current contents as `.bsx` data (Save As / export).
    public func bsxData() -> Data {
        inventory.bsxData(changelogID: changelogID())
    }

    // MARK: File changes

    /// The library renamed or moved the file.
    func fileDidMove(to url: URL, id: InventoryID) {
        fileURL = url
        inventory.fileURL = url
        self.id = id
    }

    /// The file changed on disk (e.g. synced from another device). Reloads when nothing would be lost.
    func fileDidChange(modificationDate: Date?, database: BrickLink.Database?) async {
        guard state != .loading, !hasUnsavedChanges, saveTask == nil,
              let modificationDate,
              // Metadata dates can be rounded differently from our own write's.
              abs(modificationDate.timeIntervalSince(fileModificationDate ?? .distantPast)) > 1 else { return }
        await load(database: database)
    }
}
