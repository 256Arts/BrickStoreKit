import Foundation
import os

extension BrickLink {
    /// Price guides: memory cache → disk cache → BrickLink's affiliate API.
    ///
    /// Port of `PriceGuideCache` and `BatchedAffiliateAPIPGRetriever` (priceguide.cpp). Requests are
    /// collected for up to 100 ms and sent in batches of up to 500, one batch at a time; a request
    /// for a different VAT type waits for the next batch. Concurrent requests for one price guide
    /// share a single fetch, and cancelling the calling task removes it from the queue.
    public actor PriceGuideCache {
        public static let defaultUpdateInterval: TimeInterval = 14 * 86_400

        /// `Caches/BrickStoreKit/priceguides.sqlite`
        public static var defaultFileURL: URL {
            URL.cachesDirectory.appending(path: "BrickStoreKit/priceguides.sqlite")
        }

        /// Price guides older than this are fetched again; 0 never refreshes cached ones.
        public var updateInterval: TimeInterval
        public func setUpdateInterval(_ interval: TimeInterval) { updateInterval = interval }

        /// The affiliate API key: `Database.apiKeys["affiliate"]`. Refresh it after a database update.
        public private(set) var apiKey: String?
        public func setAPIKey(_ key: String?) {
            if let key, !key.isEmpty { apiKey = key }
        }

        private var memory = MemoryCache<PriceGuide.Key, PriceGuide>(maxCost: 5000)
        private let disk: DiskCache?
        private let session: URLSession
        private let fetches = SharedFetches<PriceGuide.Key, PriceGuide.Data>()
        private let now: @Sendable () -> Date
        private let maxBatchSize: Int
        private let maxBatchAge: Duration
        private static let log = Logger(subsystem: "BrickStoreKit", category: "PriceGuide")

        // Batching
        private struct Request {
            let key: PriceGuide.Key
            let continuation: CheckedContinuation<PriceGuide.Data, any Error>
            let enqueued: ContinuousClock.Instant
            let highPriority: Bool
        }
        private var queue: [Request] = []
        private var batchTask: Task<Void, Never>?
        private var timerTask: Task<Void, Never>?
        private var currentVatType = VatType.excluded

        /// - Parameter fileURL: The disk cache; `nil` keeps price guides in memory only.
        public init(apiKey: String?,
                    fileURL: URL? = PriceGuideCache.defaultFileURL,
                    session: URLSession = .shared,
                    updateInterval: TimeInterval = PriceGuideCache.defaultUpdateInterval) {
            self.init(apiKey: apiKey, fileURL: fileURL, session: session, updateInterval: updateInterval,
                      maxBatchSize: PriceGuide.BatchAPI.maxBatchSize, maxBatchAge: PriceGuide.BatchAPI.maxBatchAge, now: { .now })
        }

        /// Uses the database's affiliate API key.
        public init(database: Database, fileURL: URL? = PriceGuideCache.defaultFileURL, session: URLSession = .shared) {
            self.init(apiKey: database.apiKeys["affiliate"], fileURL: fileURL, session: session)
        }

        init(apiKey: String?, fileURL: URL?, session: URLSession, updateInterval: TimeInterval,
             maxBatchSize: Int, maxBatchAge: Duration, now: @escaping @Sendable () -> Date) {
            self.apiKey = apiKey
            self.disk = fileURL.flatMap { url in
                do { return try DiskCache(url: url) } catch {
                    Self.log.error("Price guide disk cache unavailable: \(error)")
                    return nil
                }
            }
            self.session = session
            self.updateInterval = updateInterval
            self.maxBatchSize = maxBatchSize
            self.maxBatchAge = maxBatchAge
            self.now = now
        }

        /// The cached price guide, if any — possibly outdated (see `isUpdateNeeded`). Never fetches.
        public func cachedPriceGuide(for key: PriceGuide.Key) -> PriceGuide? {
            if let pg = memory.value(for: key) { return pg }
            guard let entry = disk?.entry(for: key.cacheID, now: now()), let json = entry.data,
                  let data = try? JSONDecoder().decode(PriceGuide.Data.self, from: json) else { return nil }
            let pg = PriceGuide(key: key, data: data, lastUpdated: entry.updated)
            memory.insert(pg, for: key)
            return pg
        }

        /// The cached price guides among `keys`, possibly outdated. Never fetches (for previews).
        public func cachedPriceGuides(for keys: some Sequence<PriceGuide.Key>) -> [PriceGuide.Key: PriceGuide] {
            var result: [PriceGuide.Key: PriceGuide] = [:]
            for key in keys where result[key] == nil {
                if let pg = cachedPriceGuide(for: key) { result[key] = pg }
            }
            return result
        }

        /// Returns the cached price guide while it is current, otherwise fetches it.
        ///
        /// - Parameter highPriority: Jump ahead of queued requests (e.g. for the selected lot).
        public func priceGuide(for key: PriceGuide.Key, forceUpdate: Bool = false, highPriority: Bool = false) async throws -> PriceGuide {
            if !forceUpdate, let cached = cachedPriceGuide(for: key), !isUpdateNeeded(cached) {
                return cached
            }
            let data = try await fetches.value(for: key) { [weak self] in
                guard let self else { throw CancellationError() }
                return try await self.enqueue(key, highPriority: highPriority)
            }
            let pg = PriceGuide(key: key, data: data, lastUpdated: now())
            store(pg)
            return pg
        }

        public func priceGuide(for item: Item, color: Color?, vatType: VatType = .excluded,
                               forceUpdate: Bool = false, highPriority: Bool = false) async throws -> PriceGuide? {
            guard let key = PriceGuide.Key(item: item, color: color, vatType: vatType) else { return nil }
            return try await priceGuide(for: key, forceUpdate: forceUpdate, highPriority: highPriority)
        }

        /// Fetches many price guides through as few batches as possible. Failed ones are left out.
        public func priceGuides(for keys: some Sequence<PriceGuide.Key>, forceUpdate: Bool = false) async -> [PriceGuide.Key: PriceGuide] {
            await withTaskGroup(of: PriceGuide?.self) { group in
                for key in Set(keys) {
                    group.addTask { try? await self.priceGuide(for: key, forceUpdate: forceUpdate) }
                }
                var result: [PriceGuide.Key: PriceGuide] = [:]
                for await pg in group { if let pg { result[pg.key] = pg } }
                return result
            }
        }

        public func isUpdateNeeded(_ pg: PriceGuide) -> Bool {
            updateInterval > 0 && now().timeIntervalSince(pg.lastUpdated) > updateInterval
        }

        /// Cancels all queued and running fetches; their callers get a `CancellationError`.
        public func cancelAll() {
            fetches.cancelAll()
            for request in queue { request.continuation.resume(throwing: CancellationError()) }
            queue.removeAll()
            timerTask?.cancel()
            timerTask = nil
            batchTask?.cancel()
        }

        public func clearMemoryCache() { memory.removeAll() }

        public func removeAll() {
            memory.removeAll()
            disk?.removeAll()
        }

        var queuedKeys: [PriceGuide.Key] { queue.map(\.key) }

        private func store(_ pg: PriceGuide) {
            memory.insert(pg, for: pg.key)
            if let json = try? JSONEncoder().encode(pg.data) {
                disk?.store(.init(data: json, updated: pg.lastUpdated), for: pg.key.cacheID, now: now())
            }
        }

        // MARK: Batching

        private func enqueue(_ key: PriceGuide.Key, highPriority: Bool) async throws -> PriceGuide.Data {
            guard apiKey != nil else { throw FetchError.missingAPIKey }
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    if Task.isCancelled {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    let request = Request(key: key, continuation: continuation, enqueued: .now, highPriority: highPriority)
                    if highPriority, let i = queue.firstIndex(where: { !$0.highPriority }) {
                        queue.insert(request, at: i)
                    } else {
                        queue.append(request)
                    }
                    check()
                }
            } onCancel: {
                Task { await self.dequeue(key) }
            }
        }

        /// Drops a request that is still waiting for its batch. (Once sent, it simply completes.)
        private func dequeue(_ key: PriceGuide.Key) {
            guard let i = queue.firstIndex(where: { $0.key == key }) else { return }
            queue.remove(at: i).continuation.resume(throwing: CancellationError())
        }

        /// Sends the next batch once it is full or its oldest request has waited long enough.
        private func check() {
            guard batchTask == nil, !queue.isEmpty else { return }

            // Serve the VAT type of the most urgent request first, if the current one has nothing queued.
            if !queue.contains(where: { $0.key.vatType == currentVatType }) {
                currentVatType = queue[0].key.vatType
            }
            let vat = currentVatType
            let eligible = queue.indices.filter { queue[$0].key.vatType == vat }
            let oldest = eligible.map { queue[$0].enqueued }.min()!

            guard eligible.count >= maxBatchSize || oldest.duration(to: .now) >= maxBatchAge else {
                if timerTask == nil {
                    let delay = maxBatchAge - oldest.duration(to: .now)
                    timerTask = Task { [weak self] in
                        try? await Task.sleep(for: delay)
                        await self?.timerFired()
                    }
                }
                return
            }

            timerTask?.cancel()
            timerTask = nil
            let picked = Set(eligible.prefix(maxBatchSize))
            let batch = picked.sorted().map { queue[$0] }
            queue = queue.indices.filter { !picked.contains($0) }.map { queue[$0] }

            let session = session, apiKey = apiKey ?? ""
            batchTask = Task { [weak self] in
                let result: Result<[PriceGuide.Key: PriceGuide.Data], any Error>
                do {
                    let request = try PriceGuide.BatchAPI.request(for: batch.map(\.key), apiKey: apiKey)
                    let (body, response) = try await session.data(for: request)
                    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                    guard status == 200 else { throw FetchError.http(status) }
                    result = .success(try PriceGuide.BatchAPI.parse(body, vatType: vat))
                } catch {
                    result = .failure(error)
                }
                await self?.batchFinished(batch, result)
            }
        }

        private func timerFired() {
            timerTask = nil
            check()
        }

        private func batchFinished(_ batch: [Request], _ result: Result<[PriceGuide.Key: PriceGuide.Data], any Error>) {
            batchTask = nil
            switch result {
            case let .success(data):
                for request in batch {
                    if let pg = data[request.key] {
                        request.continuation.resume(returning: pg)
                    } else {
                        request.continuation.resume(throwing: FetchError.invalidData("no reply for \(request.key)"))
                    }
                }
            case let .failure(error):
                Self.log.error("Price guide batch of \(batch.count) failed: \(error)")
                for request in batch { request.continuation.resume(throwing: error) }
            }
            check()
        }
    }
}
