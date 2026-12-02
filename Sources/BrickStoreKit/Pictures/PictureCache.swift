import Foundation
import os

extension BrickLink {
    public enum FetchError: Error, CustomStringConvertible, Equatable {
        case http(Int)
        case invalidData(String)
        case missingAPIKey
        case api(String)

        public var description: String {
            switch self {
            case let .http(code): "HTTP \(code) (\(HTTPURLResponse.localizedString(forStatusCode: code)))"
            case let .invalidData(why): "Invalid data: \(why)"
            case .missingAPIKey: "No BrickLink API key (update the catalog database)"
            case let .api(why): "BrickLink API error: \(why)"
            }
        }
    }

    /// Item pictures: memory cache → disk cache → `img.bricklink.com`.
    ///
    /// Port of `PictureCache` (picture.cpp). Concurrent requests for one picture share a single download,
    /// and cancelling the calling task stops waiting (and the download, once nobody else waits). Images
    /// are cached as PNG with BrickLink's white background made transparent; decode with `Picture.makeImage()`.
    public actor PictureCache {
        public static let defaultUpdateInterval: TimeInterval = 180 * 86_400
        /// Missing pictures are asked for again sooner: BrickLink adds images all the time.
        static let missingPictureRetryInterval: TimeInterval = 86_400

        /// `Caches/BrickStoreKit/pictures.sqlite`
        public static var defaultFileURL: URL {
            URL.cachesDirectory.appending(path: "BrickStoreKit/pictures.sqlite")
        }

        /// Pictures older than this are downloaded again; 0 never refreshes cached pictures.
        public var updateInterval: TimeInterval
        public func setUpdateInterval(_ interval: TimeInterval) { updateInterval = interval }

        private var memory: MemoryCache<Picture.Key, Picture>
        private let disk: DiskCache?
        private let session: URLSession
        private let fetches = SharedFetches<Picture.Key, Picture>()
        private let now: @Sendable () -> Date
        private static let log = Logger(subsystem: "BrickStoreKit", category: "Pictures")

        /// - Parameters:
        ///   - fileURL: The disk cache; `nil` keeps pictures in memory only. A cache that can't be
        ///     opened is logged and skipped.
        ///   - memoryLimit: Bytes of encoded image data kept in memory.
        public init(fileURL: URL? = PictureCache.defaultFileURL,
                    session: URLSession = .shared,
                    memoryLimit: Int = 64 << 20,
                    updateInterval: TimeInterval = PictureCache.defaultUpdateInterval) {
            self.init(fileURL: fileURL, session: session, memoryLimit: memoryLimit, updateInterval: updateInterval, now: { .now })
        }

        init(fileURL: URL?, session: URLSession, memoryLimit: Int, updateInterval: TimeInterval, now: @escaping @Sendable () -> Date) {
            self.disk = fileURL.flatMap { url in
                do { return try DiskCache(url: url) } catch {
                    Self.log.error("Picture disk cache unavailable: \(error)")
                    return nil
                }
            }
            self.session = session
            self.memory = MemoryCache(maxCost: memoryLimit)
            self.updateInterval = updateInterval
            self.now = now
        }

        /// The cached picture, if any — possibly outdated (see `isUpdateNeeded`). Never downloads.
        public func cachedPicture(for key: Picture.Key) -> Picture? {
            if let pic = memory.value(for: key) { return pic }
            guard let entry = disk?.entry(for: key.cacheID, now: now()) else { return nil }
            let pic = Picture(key: key, data: entry.data, lastUpdated: entry.updated)
            remember(pic)
            return pic
        }

        /// Returns the cached picture while it is current, otherwise downloads it.
        ///
        /// Throws when the download fails; show `cachedPicture(for:)` meanwhile to fall back to an outdated one.
        public func picture(for key: Picture.Key, forceUpdate: Bool = false) async throws -> Picture {
            if !forceUpdate, let cached = cachedPicture(for: key), !isUpdateNeeded(cached) {
                return cached
            }
            let session = session, now = now
            let pic = try await fetches.value(for: key) {
                try await Self.download(key, session: session, now: now())
            }
            store(pic)
            return pic
        }

        public func picture(for item: Item, color: Color? = nil, forceUpdate: Bool = false) async throws -> Picture? {
            guard let key = Picture.Key(item: item, color: color) else { return nil }
            return try await picture(for: key, forceUpdate: forceUpdate)
        }

        public func isUpdateNeeded(_ picture: Picture) -> Bool {
            let interval = picture.exists ? updateInterval : min(updateInterval, Self.missingPictureRetryInterval)
            return interval > 0 && now().timeIntervalSince(picture.lastUpdated) > interval
        }

        /// Cancels all downloads; their callers get a `CancellationError`.
        public func cancelAll() { fetches.cancelAll() }

        public func clearMemoryCache() { memory.removeAll() }

        /// Empties the memory and the disk cache.
        public func removeAll() {
            memory.removeAll()
            disk?.removeAll()
        }

        /// Drops the least recently used pictures from disk until they fit into `bytes`.
        public func trimDiskCache(toBytes bytes: Int) { disk?.trim(toBytes: bytes) }

        public var diskCacheSize: Int { disk?.dataSize ?? 0 }

        private func remember(_ pic: Picture) {
            memory.insert(pic, for: pic.key, cost: max(pic.data?.count ?? 0, 256))
        }

        private func store(_ pic: Picture) {
            remember(pic)
            disk?.store(.init(data: pic.data, updated: pic.lastUpdated), for: pic.key.cacheID, now: now())
        }

        static func download(_ key: Picture.Key, session: URLSession, now: Date) async throws -> Picture {
            let (data, response) = try await session.data(from: key.url)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            switch status {
            case 200:
                guard Picture.isImage(data) else { throw FetchError.invalidData("not an image (\(key))") }
                try Task.checkCancellation()
                let cleared = Picture.removingWhiteBackground(from: data) ?? data
                return Picture(key: key, data: cleared, lastUpdated: now)
            case 404:
                // Remembered, so we don't ask again on every lookup.
                return Picture(key: key, data: nil, lastUpdated: now)
            default:
                throw FetchError.http(status)
            }
        }
    }
}
