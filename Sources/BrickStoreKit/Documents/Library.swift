import Foundation
import Observation

/// The local inventories: `.bsx` files in the app's iCloud Documents folder (BrickStore in iCloud
/// Drive), or the local Documents folder when iCloud is unavailable.
@MainActor @Observable
public final class Library {
    public struct Item: Identifiable, Hashable, Sendable {
        public var url: URL
        public var modificationDate: Date?
        /// `false` for iCloud files not downloaded to this device yet (opening downloads them).
        public var isDownloaded: Bool

        public var fileName: String { url.lastPathComponent }
        public var name: String { url.deletingPathExtension().lastPathComponent }
        public var id: InventoryID { .library(fileName) }
    }

    public enum Location: Equatable, Sendable {
        case iCloud
        case local
    }

    public static let fileExtension = "bsx"

    /// Sorted by name, as Finder does.
    public private(set) var items: [Item] = []
    public private(set) var folderURL: URL?
    public private(set) var location: Location?

    @ObservationIgnored private let fixedFolder: URL?
    @ObservationIgnored private var query: NSMetadataQuery?
    @ObservationIgnored private var observers: [any NSObjectProtocol] = []
    @ObservationIgnored private var startTask: Task<Void, Never>?
    /// Called when files change on disk, e.g. synced from another device.
    @ObservationIgnored var onItemsChanged: (@MainActor ([Item]) -> Void)?

    /// - Parameter folderURL: a fixed local folder (tests); `nil` uses iCloud when available.
    public init(folderURL: URL? = nil) {
        fixedFolder = folderURL
    }

    isolated deinit {
        query?.stop()
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    /// Finds the folder and starts listing it. Safe to call repeatedly.
    public func start() async {
        if let startTask { return await startTask.value }
        let task = Task { await locate() }
        startTask = task
        await task.value
    }

    private func locate() async {
        if let fixedFolder {
            try? FileManager.default.createDirectory(at: fixedFolder, withIntermediateDirectories: true)
            folderURL = fixedFolder
            location = .local
            refresh()
            return
        }
        // Resolving the ubiquity container can block, so do it off the main actor.
        let iCloud = await Task.detached { () -> URL? in
            guard let container = FileManager.default.url(forUbiquityContainerIdentifier: nil) else { return nil }
            let documents = container.appending(path: "Documents", directoryHint: .isDirectory)
            try? FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
            return documents
        }.value
        if let iCloud {
            folderURL = iCloud
            location = .iCloud
            refresh()
            startQuery()
        } else {
            let local = URL.documentsDirectory
            try? FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
            folderURL = local
            location = .local
            refresh()
        }
    }

    /// Re-reads the folder (local files) — iCloud changes arrive through a metadata query.
    public func refresh() {
        guard let folderURL else { return }
        let keys: [URLResourceKey] = [.contentModificationDateKey, .ubiquitousItemDownloadingStatusKey]
        let urls = (try? FileManager.default.contentsOfDirectory(at: folderURL, includingPropertiesForKeys: keys,
                                                                 options: .skipsHiddenFiles)) ?? []
        var found = urls.filter { $0.pathExtension.lowercased() == Self.fileExtension }.map { url in
            let values = try? url.resourceValues(forKeys: Set(keys))
            let status = values?.ubiquitousItemDownloadingStatus
            return Item(url: url, modificationDate: values?.contentModificationDate,
                        isDownloaded: status == nil || status == .current || status == .downloaded)
        }
        // On iOS, iCloud files that aren't downloaded only show up in the metadata query.
        if location == .iCloud {
            let names = Set(found.map(\.fileName))
            found += items.filter { !names.contains($0.fileName) && !$0.isDownloaded }
        }
        setItems(found)
    }

    private func startQuery() {
        let query = NSMetadataQuery()
        query.searchScopes = [NSMetadataQueryUbiquitousDocumentsScope]
        query.predicate = NSPredicate(format: "%K LIKE[c] %@", NSMetadataItemFSNameKey, "*.\(Self.fileExtension)")
        for name in [Notification.Name.NSMetadataQueryDidFinishGathering, .NSMetadataQueryDidUpdate] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: query, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.queryDidUpdate() }
            })
        }
        self.query = query
        query.start()
    }

    private func queryDidUpdate() {
        guard let query, let folderURL else { return }
        query.disableUpdates()
        defer { query.enableUpdates() }
        let folder = folderURL.standardizedFileURL.path(percentEncoded: false)
        let found = (0 ..< query.resultCount).compactMap { index -> Item? in
            guard let result = query.result(at: index) as? NSMetadataItem,
                  let url = result.value(forAttribute: NSMetadataItemURLKey) as? URL,
                  // Only the top level: subfolders aren't shown (yet).
                  url.deletingLastPathComponent().standardizedFileURL.path(percentEncoded: false) == folder
            else { return nil }
            let status = result.value(forAttribute: NSMetadataUbiquitousItemDownloadingStatusKey) as? String
            return Item(url: url,
                        modificationDate: result.value(forAttribute: NSMetadataItemFSContentChangeDateKey) as? Date,
                        isDownloaded: status != NSMetadataUbiquitousItemDownloadingStatusNotDownloaded)
        }
        setItems(found)
    }

    private func setItems(_ found: [Item]) {
        let sorted = found.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        guard sorted != items else { return }
        items = sorted
        onItemsChanged?(sorted)
    }

    // MARK: Lookup

    public func item(named fileName: String) -> Item? {
        items.first { $0.fileName == fileName }
    }

    /// The file URL for a library file name (whether or not it's listed yet).
    public func url(forFileName fileName: String) -> URL? {
        folderURL?.appending(path: fileName, directoryHint: .notDirectory)
    }

    /// The library file name for `url`, if it is directly inside the library folder.
    public func fileName(for url: URL) -> String? {
        guard let folderURL else { return nil }
        let parent = url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        guard parent.path(percentEncoded: false) == folderURL.resolvingSymlinksInPath().standardizedFileURL.path(percentEncoded: false)
        else { return nil }
        return url.lastPathComponent
    }

    // MARK: Changes

    public enum LibraryError: LocalizedError {
        case unavailable
        case invalidName
        case nameTaken(String)

        public var errorDescription: String? {
            switch self {
            case .unavailable: String(localized: "The library folder isn't available.")
            case .invalidName: String(localized: "Choose a name that isn't empty and doesn't contain “/” or “:”.")
            case let .nameTaken(name): String(localized: "An inventory named “\(name)” already exists.")
            }
        }
    }

    /// Writes `data` as a new library file, named `name` or `name 2`, `name 3`… if taken.
    @discardableResult
    public func create(named name: String, data: Data) async throws -> Item {
        guard let folderURL else { throw LibraryError.unavailable }
        let base = try Self.validated(name)
        let taken = Set(items.map { $0.fileName.lowercased() })
            .union(Self.existingFileNames(in: folderURL))
        let fileName = Self.uniqueFileName(base: base, taken: taken)
        let url = folderURL.appending(path: fileName, directoryHint: .notDirectory)
        let modified = try await Task.detached { try FileCoordination.write(data, to: url) }.value
        let item = Item(url: url, modificationDate: modified, isDownloaded: true)
        setItems(items + [item])
        return item
    }

    /// Renames a file; returns the renamed item (its `id` changes with the name).
    @discardableResult
    public func rename(_ item: Item, to newName: String) async throws -> Item {
        let base = try Self.validated(newName)
        guard base != item.name else { return item }
        let fileName = "\(base).\(Self.fileExtension)"
        let destination = item.url.deletingLastPathComponent().appending(path: fileName, directoryHint: .notDirectory)
        // Allow changing only the case of a name.
        if fileName.lowercased() != item.fileName.lowercased(), items.contains(where: { $0.fileName.lowercased() == fileName.lowercased() }) {
            throw LibraryError.nameTaken(base)
        }
        let source = item.url
        try await Task.detached { try FileCoordination.move(source, to: destination) }.value
        var renamed = item
        renamed.url = destination
        setItems(items.filter { $0.fileName != item.fileName } + [renamed])
        return renamed
    }

    /// Moves a file to the Trash (Recently Deleted in Files).
    public func delete(_ item: Item) async throws {
        let url = item.url
        try await Task.detached { try FileCoordination.delete(url) }.value
        setItems(items.filter { $0.fileName != item.fileName })
    }

    // MARK: Names

    /// Trims `name` and rejects names that can't be file names.
    static func validated(_ name: String) throws -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("."), !trimmed.contains("/"), !trimmed.contains(":") else {
            throw LibraryError.invalidName
        }
        return trimmed
    }

    /// `base.bsx`, else `base 2.bsx`, `base 3.bsx`… — `taken` holds lowercased file names.
    static func uniqueFileName(base: String, taken: Set<String>) -> String {
        var candidate = "\(base).\(fileExtension)"
        var number = 2
        while taken.contains(candidate.lowercased()) {
            candidate = "\(base) \(number).\(fileExtension)"
            number += 1
        }
        return candidate
    }

    private static func existingFileNames(in folder: URL) -> Set<String> {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? []
        // Includes iOS's `.Name.bsx.icloud` placeholders for files not downloaded yet.
        return Set(names.map { name in
            var name = name.lowercased()
            if name.hasPrefix("."), name.hasSuffix(".icloud") { name = String(name.dropFirst().dropLast(7)) }
            return name
        })
    }
}
