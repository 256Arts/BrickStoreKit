import Foundation
import Observation

/// Owns the on-disk catalog database: loads it, checks for updates at launch and on demand, and keeps
/// the previous database whenever an update fails.
@MainActor @Observable
public final class DatabaseStore {
    public enum State: Sendable, Equatable {
        /// Opening the local file, or downloading it for the first time.
        case loading
        case ready
        /// A newer database is downloading; `database` still serves the old one.
        case updating
        /// Nothing usable (`database == nil`), or the last update failed (old `database` kept).
        case error(String)
    }

    public private(set) var state: State = .loading
    public private(set) var database: BrickLink.Database?
    /// When the database file on disk was last replaced by a download.
    public private(set) var lastUpdated: Date?
    /// When we last successfully asked the server (including "not modified").
    public private(set) var lastChecked: Date?

    public let fileURL: URL
    @ObservationIgnored private let remote: URL
    @ObservationIgnored private let session: URLSession
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var started = false

    /// Default location: `Application Support/BrickStoreKit/database-v12`.
    public static var defaultDirectory: URL {
        URL.applicationSupportDirectory.appending(path: "BrickStoreKit", directoryHint: .isDirectory)
    }

    public init(directory: URL = DatabaseStore.defaultDirectory,
                remote: URL = BrickLink.Database.remoteURL,
                session: URLSession = .shared) {
        self.fileURL = directory.appending(path: BrickLink.Database.fileName)
        self.remote = remote
        self.session = session
    }

    /// Opens the local database (if any), then checks for an update in the background. Only the
    /// first call does anything (the app, App Intents and the MCP server all call it).
    public func start() {
        guard !started else { return }
        started = true
        loadLocal()
        checkForUpdates()
    }

    /// Checks for (and installs) a newer database. A running check is reused.
    @discardableResult
    public func checkForUpdates(force: Bool = false) -> Task<Void, Never> {
        if let task { return task }
        let task = Task { [weak self] in
            await self?.performUpdate(force: force)
            self?.task = nil
        }
        self.task = task
        return task
    }

    private func loadLocal() {
        state = .loading
        guard FileManager.default.fileExists(atPath: fileURL.path(percentEncoded: false)) else { return }
        do {
            database = try BrickLink.Database(contentsOf: fileURL)
            lastUpdated = Self.modificationDate(fileURL)
            state = .ready
        } catch {
            // A corrupt local file is useless; drop it so the update downloads afresh.
            try? FileManager.default.removeItem(at: fileURL)
            state = .error("\(error)")
        }
    }

    private func performUpdate(force: Bool) async {
        let hadDatabase = database != nil
        state = hadDatabase ? .updating : .loading
        let url = fileURL, remote = remote, session = session
        do {
            let result = try await BrickLink.Database.update(at: url, from: remote, force: force || !hadDatabase, session: session)
            if result == .updated || !hadDatabase {
                let opened = try await Task.detached { try BrickLink.Database(contentsOf: url) }.value
                database = opened
                lastUpdated = Self.modificationDate(url)
            }
            lastChecked = .now
            state = .ready
        } catch {
            // Keep serving the old database, if there is one.
            state = .error("\(error)")
        }
    }

    private static func modificationDate(_ url: URL) -> Date? {
        try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }
}
