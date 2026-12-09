import CoreGraphics
import Foundation
import ImageIO
import Synchronization
import Testing
@testable import BrickCore
@testable import BrickInventoryTools
@testable import BrickStoreKit

/// Serves canned responses per host, so suites hitting different hosts can run side by side.
final class HostStub: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest, Data?) -> (Int, Data)
    typealias FullHandler = @Sendable (URLRequest, Data?) -> (Int, [String: String], Data)
    static let handlers = Mutex<[String: FullHandler]>([:])
    static let log = Mutex<[String: [(URLRequest, Data?)]]>([:])

    static func serve(_ host: String, _ handler: @escaping Handler) {
        serveWithHeaders(host) { request, body in
            let (code, data) = handler(request, body)
            return (code, [:], data)
        }
    }

    /// Like `serve`, with response headers (e.g. `Location` for redirects).
    static func serveWithHeaders(_ host: String, _ handler: @escaping FullHandler) {
        handlers.withLock { $0[host] = handler }
        log.withLock { $0[host] = [] }
    }
    static func requests(_ host: String) -> [(URLRequest, Data?)] { log.withLock { $0[host] ?? [] } }

    static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.protocolClasses = [HostStub.self]
        return URLSession(configuration: c)
    }()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let host = request.url?.host() ?? ""
        let body = request.httpBody ?? request.httpBodyStream.map(Self.read)
        Self.log.withLock { $0[host, default: []].append((request, body)) }
        guard let handler = Self.handlers.withLock({ $0[host] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        let (code, headers, data) = handler(request, body)
        let response = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}

    private static func read(_ stream: InputStream) -> Data {
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let n = stream.read(&buffer, maxLength: buffer.count)
            guard n > 0 else { break }
            data.append(buffer, count: n)
        }
        return data
    }
}

/// A settable clock for expiry tests.
final class TestClock: Sendable {
    private let value = Mutex(Date(timeIntervalSince1970: 1_800_000_000))
    var now: Date { value.withLock { $0 } }
    func advance(days: Double) { value.withLock { $0 += days * 86_400 } }
}

func temporaryCacheURL() -> URL {
    URL.temporaryDirectory.appending(path: "BSKCache-\(UUID().uuidString)/cache.sqlite")
}

// MARK: - Building blocks

@Suite struct MemoryCacheTests {
    @Test func evictsLeastRecentlyUsedByCost() {
        var cache = MemoryCache<Int, String>(maxCost: 10)
        cache.insert("a", for: 1, cost: 4)
        cache.insert("b", for: 2, cost: 4)
        #expect(cache.value(for: 1) == "a") // 1 is now more recent than 2
        cache.insert("c", for: 3, cost: 4)
        #expect(cache.peek(2) == nil)
        #expect(cache.peek(1) == "a")
        #expect(cache.peek(3) == "c")
        #expect(cache.totalCost == 8)
    }

    @Test func replacingAdjustsCost() {
        var cache = MemoryCache<Int, String>(maxCost: 100)
        cache.insert("a", for: 1, cost: 30)
        cache.insert("b", for: 1, cost: 10)
        #expect(cache.totalCost == 10)
        #expect(cache.count == 1)
        cache.remove(1)
        #expect(cache.totalCost == 0)
    }
}

@Suite struct DiskCacheTests {
    @Test func storesReadsAndPersists() throws {
        let url = temporaryCacheURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let t = Date(timeIntervalSince1970: 1_800_000_000.123)
        do {
            let cache = try DiskCache(url: url)
            cache.store(.init(data: Data([1, 2, 3]), updated: t), for: "a")
            cache.store(.init(data: nil, updated: t), for: "missing")
            #expect(cache.entry(for: "a") == .init(data: Data([1, 2, 3]), updated: t))
            #expect(cache.entry(for: "missing") == .init(data: nil, updated: t))
            #expect(cache.entry(for: "nope") == nil)
            cache.store(.init(data: Data([4]), updated: t + 1), for: "a")
            #expect(cache.entry(for: "a")?.data == Data([4]))
        }
        let reopened = try DiskCache(url: url)
        #expect(reopened.count == 2)
        #expect(reopened.entry(for: "a")?.updated == t + 1)
        reopened.remove("a")
        #expect(reopened.entry(for: "a") == nil)
    }

    @Test func trimDropsLeastRecentlyAccessed() throws {
        let url = temporaryCacheURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let cache = try DiskCache(url: url)
        let t = Date(timeIntervalSince1970: 1_800_000_000)
        for (i, id) in ["a", "b", "c"].enumerated() {
            cache.store(.init(data: Data(count: 100), updated: t), for: id, now: t + Double(i))
        }
        _ = cache.entry(for: "a", now: t + 10) // touch: "b" is now the oldest
        cache.trim(toBytes: 250)
        #expect(cache.entry(for: "b") == nil)
        #expect(cache.entry(for: "a") != nil)
        #expect(cache.entry(for: "c") != nil)
        #expect(cache.dataSize == 200)
    }

    @Test func replacesCorruptFile() throws {
        let url = temporaryCacheURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0x42, count: 4096).write(to: url)
        let cache = try DiskCache(url: url)
        cache.store(.init(data: Data([1]), updated: .now), for: "x")
        #expect(cache.count == 1)
    }
}

@Suite struct SharedFetchesTests {
    @Test func concurrentCallersShareOneFetch() async throws {
        let fetches = SharedFetches<String, Int>()
        let calls = Mutex(0)
        let results = try await withThrowingTaskGroup(of: Int.self) { group in
            for _ in 0..<5 {
                group.addTask {
                    try await fetches.value(for: "k") {
                        calls.withLock { $0 += 1 }
                        try await Task.sleep(for: .milliseconds(100))
                        return 42
                    }
                }
            }
            return try await group.reduce(into: []) { $0.append($1) }
        }
        #expect(results == [42, 42, 42, 42, 42])
        #expect(calls.withLock { $0 } == 1)
        #expect(fetches.activeKeys.isEmpty)
    }

    @Test func cancellingOneCallerKeepsTheFetchForOthers() async throws {
        let fetches = SharedFetches<String, Int>()
        let fetch: @Sendable () async throws -> Int = {
            try await Task.sleep(for: .milliseconds(200))
            return 7
        }
        let cancelled = Task { try await fetches.value(for: "k", fetch: fetch) }
        let kept = Task { try await fetches.value(for: "k", fetch: fetch) }
        try await Task.sleep(for: .milliseconds(50))
        cancelled.cancel()
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        #expect(try await kept.value == 7)
    }

    @Test func cancellingEveryCallerCancelsTheFetch() async throws {
        let fetches = SharedFetches<String, Int>()
        let sawCancellation = Mutex(false)
        let task = Task {
            try await fetches.value(for: "k") {
                do { try await Task.sleep(for: .seconds(10)) } catch {
                    sawCancellation.withLock { $0 = true }
                    throw error
                }
                return 1
            }
        }
        try await Task.sleep(for: .milliseconds(50))
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(fetches.activeKeys.isEmpty)
        try await Task.sleep(for: .milliseconds(50))
        #expect(sawCancellation.withLock { $0 })
        // A new caller starts afresh instead of joining the cancelled fetch.
        #expect(try await fetches.value(for: "k") { 2 } == 2)
    }

    @Test func alreadyCancelledCallerFailsImmediately() async {
        let fetches = SharedFetches<String, Int>()
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await fetches.value(for: "k") { 1 }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}

// MARK: - Pictures

/// A 1×1 PNG.
let tinyPNG = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8DwHwAFBQIAX8jx0gAAAABJRU5ErkJggg==")!

@Suite(.serialized) struct PictureCacheTests {
    let host = "img.bricklink.com"
    let key = BrickLink.Picture.Key(itemTypeID: "P", itemID: "3001", colorID: 5)

    func makeCache(_ url: URL?, _ clock: TestClock) -> BrickLink.PictureCache {
        BrickLink.PictureCache(fileURL: url, session: HostStub.session, memoryLimit: 1 << 20,
                               updateInterval: BrickLink.PictureCache.defaultUpdateInterval, now: { clock.now })
    }

    @Test func keyURLAndCacheID() {
        #expect(key.url.absoluteString == "https://img.bricklink.com/ItemImage/PN/5/3001.png")
        #expect(key.cacheID == "P3001@5")
        let odd = BrickLink.Picture.Key(itemTypeID: "M", itemID: "sw 01/a", colorID: 0)
        #expect(odd.url.absoluteString == "https://img.bricklink.com/ItemImage/MN/0/sw%2001%2Fa.png")
    }

    @Test func downloadsOnceThenServesFromCache() async throws {
        let url = temporaryCacheURL(), clock = TestClock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        HostStub.serve(host) { _, _ in (200, tinyPNG) }

        let cache = makeCache(url, clock)
        let pic = try await cache.picture(for: key)
        #expect(pic.data == tinyPNG)
        #expect(pic.lastUpdated == clock.now)
        #expect(pic.pixelSize == CGSize(width: 1, height: 1))
        #expect(pic.makeImage() != nil)
        _ = try await cache.picture(for: key)
        #expect(HostStub.requests(host).count == 1)
        #expect(HostStub.requests(host).first?.0.url == key.url)

        // A new cache instance finds it on disk.
        let fresh = makeCache(url, clock)
        #expect(await fresh.cachedPicture(for: key)?.data == tinyPNG)
        _ = try await fresh.picture(for: key)
        #expect(HostStub.requests(host).count == 1)
    }

    @Test func expiredPicturesAreDownloadedAgain() async throws {
        let clock = TestClock()
        HostStub.serve(host) { _, _ in (200, tinyPNG) }
        let cache = makeCache(nil, clock)
        _ = try await cache.picture(for: key)
        clock.advance(days: 179)
        _ = try await cache.picture(for: key)
        #expect(HostStub.requests(host).count == 1)
        clock.advance(days: 2)
        let stale = try #require(await cache.cachedPicture(for: key))
        #expect(await cache.isUpdateNeeded(stale))
        let pic = try await cache.picture(for: key)
        #expect(HostStub.requests(host).count == 2)
        #expect(pic.lastUpdated == clock.now)
        _ = try await cache.picture(for: key, forceUpdate: true)
        #expect(HostStub.requests(host).count == 3)
    }

    @Test func missingPicturesAreRememberedForADay() async throws {
        let url = temporaryCacheURL(), clock = TestClock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        HostStub.serve(host) { _, _ in (404, Data("Not Found".utf8)) }
        let cache = makeCache(url, clock)
        let pic = try await cache.picture(for: key)
        #expect(!pic.exists)
        #expect(pic.makeImage() == nil)
        clock.advance(days: 0.5)
        #expect(try await makeCache(url, clock).picture(for: key).exists == false)
        #expect(HostStub.requests(host).count == 1)
        clock.advance(days: 1)
        HostStub.serve(host) { _, _ in (200, tinyPNG) }
        #expect(try await cache.picture(for: key).exists)
    }

    @Test func failuresThrowAndKeepTheOldPicture() async throws {
        let clock = TestClock()
        HostStub.serve(host) { _, _ in (200, tinyPNG) }
        let cache = makeCache(nil, clock)
        _ = try await cache.picture(for: key)

        HostStub.serve(host) { _, _ in (503, Data()) }
        await #expect(throws: BrickLink.FetchError.http(503)) { try await cache.picture(for: key, forceUpdate: true) }
        HostStub.serve(host) { _, _ in (200, Data("<html>maintenance</html>".utf8)) }
        await #expect(throws: BrickLink.FetchError.self) { try await cache.picture(for: key, forceUpdate: true) }
        #expect(await cache.cachedPicture(for: key)?.data == tinyPNG)
    }

    @Test func concurrentRequestsShareADownload() async throws {
        HostStub.serve(host) { _, _ in (200, tinyPNG) }
        let cache = makeCache(nil, TestClock())
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<8 { group.addTask { _ = try await cache.picture(for: key) } }
            try await group.waitForAll()
        }
        #expect(HostStub.requests(host).count == 1)
    }

    @Test func removesOnlyBorderConnectedWhite() throws {
        // 8×8 white, with a grey ring (2…5) around a white centre (3…4), like a white part on BrickLink's background.
        let size = 8
        var px = [UInt8](repeating: 255, count: size * size * 4)
        func set(_ x: Int, _ y: Int, _ v: UInt8) { let p = (y * size + x) * 4; px[p] = v; px[p + 1] = v; px[p + 2] = v }
        for i in 2...5 { set(i, 2, 128); set(i, 5, 128); set(2, i, 128); set(5, i, 128) }
        let ctx = try #require(CGContext(data: &px, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
                                         space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let out = NSMutableData()
        let dest = try #require(CGImageDestinationCreateWithData(out, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(dest, try #require(ctx.makeImage()), nil)
        #expect(CGImageDestinationFinalize(dest))

        let cleared = try #require(BrickLink.Picture.removingWhiteBackground(from: out as Data))
        let image = try #require(BrickLink.Picture(key: key, data: cleared, lastUpdated: .now).makeImage())
        var result = [UInt8](repeating: 0, count: size * size * 4)
        let read = try #require(CGContext(data: &result, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
                                          space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        read.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
        func alpha(_ x: Int, _ y: Int) -> UInt8 { result[(y * size + x) * 4 + 3] }
        #expect(alpha(0, 0) == 0)
        #expect(alpha(1, 4) == 0)
        #expect(alpha(2, 3) == 127)  // grey rim un-blended from white
        #expect(alpha(3, 3) == 255)  // enclosed white stays
        #expect(alpha(4, 4) == 255)

        // Nothing to remove: no white border.
        #expect(BrickLink.Picture.removingWhiteBackground(from: tinyPNG) == nil)
    }

    @Test func keyFromCatalogItem() async throws {
        let (db, _) = try await Fixture.catalog.value
        let brick = try #require(db.item(typeID: "P", id: "3001"))
        let red = try #require(db.color(id: 5))
        #expect(BrickLink.Picture.Key(item: brick, color: red) == key)
        let set = try #require(db.item(typeID: "S", id: "10179-1"))
        #expect(BrickLink.Picture.Key(item: set)?.url.absoluteString == "https://img.bricklink.com/ItemImage/SN/0/10179-1.png")
        #expect(BrickLink.PriceGuide.Key(item: set, color: nil) == .init(itemTypeID: "S", itemID: "10179-1", colorID: 0))
    }
}

// MARK: - Price guide

func priceGuideReply(_ entries: [(type: String, no: String, color: Int)], meta: String = #"{"code":200,"description":"OK","message":"OK"}"#) -> Data {
    let data = entries.map { e in
        """
        {"item":{"no":"\(e.no)","type":"\(e.type)"},"color_id":\(e.color),"new_or_used":"N","currency_code":"USD",
         "ordered_new":{"min_price":"0.0136","max_price":"1.4254","total_price":"327.5951","total_qty_price":"24645.0000","total_quantity":2290,"unit_quantity":177832},
         "ordered_used":{"min_price":"0.0000","max_price":"0.6616","total_price":"230.4000","total_qty_price":"13294.0000","total_quantity":3499,"unit_quantity":205390},
         "inventory_new":{"min_price":"0.0135","max_price":"7.5000","total_price":"500.1625","total_qty_price":"54209.0000","total_quantity":3224,"unit_quantity":286636},
         "inventory_used":{"min_price":"0.0025","max_price":"15.0000","total_price":"0.0000","total_qty_price":"0.0000","total_quantity":0,"unit_quantity":0}}
        """
    }
    return Data(#"{"meta":\#(meta),"data":[\#(data.joined(separator: ","))]}"#.utf8)
}

@Suite struct PriceGuideParsingTests {
    typealias Key = BrickLink.PriceGuide.Key

    @Test func parsesBatchReply() throws {
        let reply = priceGuideReply([("PART", "3001", 5), ("SET", "10179-1", 0)])
        let result = try AffiliatePriceGuideProvider.parse(reply, vatType: .eu)
        #expect(result.count == 2)
        let data = try #require(result[Key(itemTypeID: "P", itemID: "3001", colorID: 5, vatType: .eu)])
        #expect(result[Key(itemTypeID: "S", itemID: "10179-1", colorID: 0, vatType: .eu)] != nil)

        let sold = data[.pastSix, .new]
        #expect(sold.lots == 2290)
        #expect(sold.quantity == 177_832)
        #expect(sold.lowest == 0.0136)
        #expect(sold.highest == 1.4254)
        #expect(sold.average == 327.5951 / 2290)
        #expect(sold.quantityAverage == 24645.0 / 177_832)
        #expect(sold[.quantityAverage] == sold.quantityAverage)
        #expect(data[.current, .new].lots == 3224)
        #expect(data[.pastSix, .used].lowest == 0)
        // No lots: averages are 0, not NaN.
        #expect(data[.current, .used].isEmpty)
        #expect(data[.current, .used].average == 0)
        #expect(!data.isEmpty)
    }

    @Test func rejectsErrorsAndGarbage() {
        let bad = priceGuideReply([], meta: #"{"code":401,"description":"BAD_OAUTH_REQUEST","message":"Invalid api key"}"#)
        #expect(throws: BrickLink.FetchError.api("bad request (401). BAD_OAUTH_REQUEST: Invalid api key")) {
            try AffiliatePriceGuideProvider.parse(bad, vatType: .excluded)
        }
        #expect(throws: BrickLink.FetchError.self) { try AffiliatePriceGuideProvider.parse(Data("<html>".utf8), vatType: .excluded) }
        #expect(throws: BrickLink.FetchError.self) { try AffiliatePriceGuideProvider.parse(Data(#"{"data":[]}"#.utf8), vatType: .excluded) }
    }

    @Test func skipsUnknownItemTypes() throws {
        let result = try AffiliatePriceGuideProvider.parse(priceGuideReply([("UNICORN", "x", 0), ("MINIFIG", "sw0001a", 0)]), vatType: .excluded)
        #expect(Array(result.keys) == [Key(itemTypeID: "M", itemID: "sw0001a", colorID: 0)])
    }

    @Test func buildsBatchRequest() throws {
        let keys = [Key(itemTypeID: "P", itemID: "3001", colorID: 5, vatType: .uk),
                    Key(itemTypeID: "O", itemID: "10179-1", colorID: 0, vatType: .uk)]
        let request = try AffiliatePriceGuideProvider.request(for: keys, apiKey: "secret")
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        let url = try #require(request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) })
        #expect(url.host == "api.bricklink.com")
        #expect(url.path == "/api/affiliate/v1/price_guide_batch")
        #expect(url.queryItems == [.init(name: "currency_code", value: "USD"), .init(name: "precision", value: "4"),
                                   .init(name: "vat_type", value: "3"), .init(name: "api_key", value: "secret")])
        #expect(String(decoding: request.httpBody!, as: UTF8.self)
                == #"[{"color_id":5,"item":{"no":"3001","type":"PART"}},{"color_id":0,"item":{"no":"10179-1","type":"ORIGINAL_BOX"}}]"#)
    }

    @Test func dataRoundTripsThroughDiskEncoding() throws {
        let data = try #require(try AffiliatePriceGuideProvider.parse(priceGuideReply([("PART", "3001", 5)]), vatType: .excluded).values.first)
        let decoded = try JSONDecoder().decode(BrickLink.PriceGuide.Data.self, from: JSONEncoder().encode(data))
        #expect(decoded == data)
    }
}

/// Answers every batch with data for exactly the requested items.
let echoPriceGuides: HostStub.Handler = { _, body in
    let items = (try? JSONSerialization.jsonObject(with: body ?? Data()) as? [[String: Any]]) ?? []
    let entries = items.map { e -> (type: String, no: String, color: Int) in
        let item = e["item"] as! [String: Any]
        return (item["type"] as! String, item["no"] as! String, e["color_id"] as! Int)
    }
    return (200, priceGuideReply(entries))
}

func batchSizes(_ host: String) -> [Int] {
    HostStub.requests(host).map { req in
        ((try? JSONSerialization.jsonObject(with: req.1 ?? Data()) as? [Any]) ?? []).count
    }
}

@Suite(.serialized) struct PriceGuideCacheTests {
    typealias Key = BrickLink.PriceGuide.Key
    let host = "api.bricklink.com"

    func makeCache(_ url: URL? = nil, _ clock: TestClock = TestClock(), apiKey: String? = "key",
                   batchSize: Int = 500, batchAge: Duration = .milliseconds(50)) -> BrickLink.PriceGuideCache {
        BrickLink.PriceGuideCache(provider: apiKey.map { provider($0, batchSize: batchSize, batchAge: batchAge) }, fileURL: url,
                                  updateInterval: BrickLink.PriceGuideCache.defaultUpdateInterval, now: { clock.now })
    }

    func provider(_ apiKey: String, batchSize: Int = 500, batchAge: Duration = .milliseconds(50)) -> AffiliatePriceGuideProvider {
        AffiliatePriceGuideProvider(apiKey: apiKey, session: HostStub.session, maxBatchSize: batchSize, maxBatchAge: batchAge)
    }

    func keys(_ n: Int, vat: BrickLink.VatType = .excluded) -> [Key] {
        (0..<n).map { Key(itemTypeID: "P", itemID: "\(3000 + $0)", colorID: 5, vatType: vat) }
    }

    @Test func batchesConcurrentRequests() async throws {
        HostStub.serve(host, echoPriceGuides)
        let cache = makeCache()
        let result = await cache.priceGuides(for: keys(7))
        #expect(result.count == 7)
        #expect(batchSizes(host) == [7])
        #expect(result[keys(1)[0]]?[.pastSix, .new].lots == 2290)
    }

    @Test func splitsAtMaxBatchSize() async throws {
        HostStub.serve(host, echoPriceGuides)
        let cache = makeCache(batchSize: 3)
        let result = await cache.priceGuides(for: keys(7))
        #expect(result.count == 7)
        #expect(batchSizes(host) == [3, 3, 1])
    }

    @Test func separatesVatTypes() async throws {
        HostStub.serve(host, echoPriceGuides)
        let cache = makeCache()
        let result = await cache.priceGuides(for: keys(2) + keys(3, vat: .norway))
        #expect(result.count == 5)
        #expect(batchSizes(host).sorted() == [2, 3])
        let vats = HostStub.requests(host).compactMap { req in
            req.0.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "vat_type" }?.value }
        }
        #expect(Set(vats) == ["0", "2"])
    }

    @Test func cachesInMemoryAndOnDiskWithExpiry() async throws {
        let url = temporaryCacheURL(), clock = TestClock()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        HostStub.serve(host, echoPriceGuides)
        let key = keys(1)[0]

        let cache = makeCache(url, clock)
        let pg = try await cache.priceGuide(for: key)
        #expect(pg.lastUpdated == clock.now)
        _ = try await cache.priceGuide(for: key)
        #expect(HostStub.requests(host).count == 1)

        let reopened = makeCache(url, clock)
        #expect(await reopened.cachedPriceGuide(for: key) == pg)
        clock.advance(days: 13)
        _ = try await reopened.priceGuide(for: key)
        #expect(HostStub.requests(host).count == 1)
        clock.advance(days: 2)
        let updated = try await reopened.priceGuide(for: key)
        #expect(HostStub.requests(host).count == 2)
        #expect(updated.lastUpdated == clock.now)
        _ = try await reopened.priceGuide(for: key, forceUpdate: true)
        #expect(HostStub.requests(host).count == 3)
    }

    @Test func failedBatchFailsEveryRequest() async throws {
        HostStub.serve(host) { _, _ in (500, Data()) }
        let cache = makeCache()
        let result = await cache.priceGuides(for: keys(3))
        #expect(result.isEmpty)
        await #expect(throws: BrickLink.FetchError.http(500)) { try await cache.priceGuide(for: keys(1)[0]) }
    }

    @Test func missingRepliesFailOnlyTheirRequest() async throws {
        HostStub.serve(host) { _, _ in (200, priceGuideReply([("PART", "3000", 5)])) }
        let cache = makeCache()
        let result = await cache.priceGuides(for: keys(2))
        #expect(Array(result.keys) == [keys(1)[0]])
    }

    @Test func requiresAProvider() async throws {
        HostStub.serve(host, echoPriceGuides)
        let cache = makeCache(apiKey: nil)
        await #expect(throws: BrickLink.FetchError.noProvider) { try await cache.priceGuide(for: keys(1)[0]) }
        #expect(HostStub.requests(host).isEmpty)
        await cache.setProvider(provider("new"))
        _ = try await cache.priceGuide(for: keys(1)[0])
        #expect(HostStub.requests(host).first?.0.url?.query()?.contains("api_key=new") == true)
    }

    @Test func cancellingRemovesQueuedRequests() async throws {
        HostStub.serve(host, echoPriceGuides)
        let cache = makeCache(batchAge: .milliseconds(300))
        let (cancelled, kept) = (keys(2)[0], keys(2)[1])
        let a = Task { try await cache.priceGuide(for: cancelled) }
        let b = Task { try await cache.priceGuide(for: kept) }
        try await Task.sleep(for: .milliseconds(100))
        #expect(Set(await cache.queuedKeys) == [cancelled, kept])
        a.cancel()
        await #expect(throws: CancellationError.self) { try await a.value }
        #expect(try await b.value.key == kept)
        #expect(batchSizes(host) == [1])
    }

    @Test func cancelAllFailsEverything() async throws {
        HostStub.serve(host, echoPriceGuides)
        let cache = makeCache(batchAge: .seconds(5))
        let tasks = keys(3).map { key in Task { try await cache.priceGuide(for: key) } }
        try await Task.sleep(for: .milliseconds(100))
        await cache.cancelAll()
        for task in tasks { await #expect(throws: CancellationError.self) { try await task.value } }
        #expect(await cache.queuedKeys.isEmpty)
        #expect(HostStub.requests(host).isEmpty)
    }

    @Test func highPriorityJumpsTheQueue() async throws {
        HostStub.serve(host, echoPriceGuides)
        let cache = makeCache(batchSize: 10, batchAge: .milliseconds(300))
        let low = keys(3)
        let urgent = Key(itemTypeID: "S", itemID: "10179-1", colorID: 0)
        let lows = low.map { key in Task { try await cache.priceGuide(for: key) } }
        try await Task.sleep(for: .milliseconds(50))
        let high = Task { try await cache.priceGuide(for: urgent, highPriority: true) }
        try await Task.sleep(for: .milliseconds(50))
        #expect(await cache.queuedKeys.first == urgent)
        _ = try await high.value
        for task in lows { _ = try await task.value }
    }
}
