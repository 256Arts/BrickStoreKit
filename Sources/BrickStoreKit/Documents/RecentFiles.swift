import Foundation
import Observation

/// `.bsx` files outside the library that were opened in place, kept as security-scoped bookmarks
/// so they reopen after relaunch. The app lists them in the library, marked as external.
@MainActor @Observable
public final class RecentFiles {
    public struct Entry: Identifiable, Codable, Hashable, Sendable {
        public let id: UUID
        public var name: String
        /// Where the file was last seen.
        public internal(set) var path: String
        var bookmark: Data
    }

    /// Most recent first.
    public private(set) var entries: [Entry]

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let key: String
    @ObservationIgnored private let limit: Int

    public init(defaults: UserDefaults = .standard, key: String = "RecentFiles", limit: Int = 10) {
        self.defaults = defaults
        self.key = key
        self.limit = limit
        entries = defaults.data(forKey: key).flatMap { try? JSONDecoder().decode([Entry].self, from: $0) } ?? []
    }

    #if os(macOS)
    private static let creationOptions: URL.BookmarkCreationOptions = .withSecurityScope
    private static let resolutionOptions: URL.BookmarkResolutionOptions = [.withSecurityScope, .withoutUI]
    #else
    // iOS bookmarks of security-scoped URLs carry the scope implicitly.
    private static let creationOptions: URL.BookmarkCreationOptions = []
    private static let resolutionOptions: URL.BookmarkResolutionOptions = .withoutUI
    #endif

    /// Remembers `url` (moving it to the top if already known). The caller must have access to it.
    @discardableResult
    public func add(_ url: URL) throws -> Entry {
        let path = url.standardizedFileURL.path(percentEncoded: false)
        let bookmark = try url.bookmarkData(options: Self.creationOptions, includingResourceValuesForKeys: nil, relativeTo: nil)
        let existing = entries.first { $0.path == path }
        let entry = Entry(id: existing?.id ?? UUID(), name: url.deletingPathExtension().lastPathComponent,
                          path: path, bookmark: bookmark)
        entries = [entry] + entries.filter { $0.id != entry.id }
        entries = Array(entries.prefix(limit))
        persist()
        return entry
    }

    public func entry(_ id: UUID) -> Entry? {
        entries.first { $0.id == id }
    }

    /// Resolves an entry's bookmark (refreshing it if stale). Start accessing the security-scoped
    /// resource before reading.
    public func url(for id: UUID) throws -> URL {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { throw CocoaError(.fileNoSuchFile) }
        var stale = false
        let url = try URL(resolvingBookmarkData: entries[index].bookmark, options: Self.resolutionOptions,
                          relativeTo: nil, bookmarkDataIsStale: &stale)
        if stale {
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            if let fresh = try? url.bookmarkData(options: Self.creationOptions, includingResourceValuesForKeys: nil, relativeTo: nil) {
                entries[index].bookmark = fresh
            }
            entries[index].path = url.standardizedFileURL.path(percentEncoded: false)
            entries[index].name = url.deletingPathExtension().lastPathComponent
            persist()
        }
        return url
    }

    public func remove(_ id: UUID) {
        entries.removeAll { $0.id == id }
        persist()
    }

    public func removeAll() {
        entries = []
        persist()
    }

    private func persist() {
        defaults.set(try? JSONEncoder().encode(entries), forKey: key)
    }
}
