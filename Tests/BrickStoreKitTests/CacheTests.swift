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

@Suite struct CatalogKeyTests {
    @Test func keysFromCatalogItems() async throws {
        let (db, _) = try await Fixture.catalog.value
        let brick = try #require(db.item(typeID: "P", id: "3001"))
        let red = try #require(db.color(id: 5))
        #expect(BrickLink.Picture.Key(item: brick, color: red) == .init(itemTypeID: "P", itemID: "3001", colorID: 5))
        let set = try #require(db.item(typeID: "S", id: "10179-1"))
        #expect(BrickLink.Picture.Key(item: set)?.url.absoluteString == "https://img.bricklink.com/ItemImage/SN/0/10179-1.png")
        #expect(BrickLink.PriceGuide.Key(item: set, color: nil) == .init(itemTypeID: "S", itemID: "10179-1", colorID: 0))
    }
}

let tinyPNG = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8DwHwAFBQIAX8jx0gAAAABJRU5ErkJggg==")!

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

        let sold = data[.recentSales, .new]
        #expect(sold.lots == 2290)
        #expect(sold.quantity == 177_832)
        #expect(sold.lowest == 0.0136)
        #expect(sold.highest == 1.4254)
        #expect(sold.average == 327.5951 / 2290)
        #expect(sold.quantityAverage == 24645.0 / 177_832)
        #expect(sold[.quantityAverage] == sold.quantityAverage)
        #expect(data[.current, .new].lots == 3224)
        #expect(data[.recentSales, .used].lowest == 0)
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
                   batchSize: Int = 500) -> BrickLink.PriceGuideCache {
        BrickLink.PriceGuideCache(provider: apiKey.map { provider($0, batchSize: batchSize) }, directory: url?.deletingLastPathComponent(),
                                  updateInterval: BrickLink.PriceGuideCache.defaultUpdateInterval, now: { clock.now })
    }

    func provider(_ apiKey: String, batchSize: Int = 500) -> AffiliatePriceGuideProvider {
        AffiliatePriceGuideProvider(apiKey: apiKey, session: HostStub.session, maxBatchSize: batchSize)
    }

    func keys(_ n: Int, vat: BrickLink.VatType = .excluded) -> [Key] {
        (0..<n).map { Key(itemTypeID: "P", itemID: "\(3000 + $0)", colorID: 5, vatType: vat) }
    }

    @Test func batchesConcurrentRequests() async throws {
        HostStub.serve(host, echoPriceGuides)
        let cache = makeCache()
        let result = await cache.priceGuides(for: keys(7))
        #expect(result.count == 7)
        #expect(batchSizes(host).reduce(0, +) == 7)
        #expect(result[keys(1)[0]]?[.recentSales, .new].lots == 2290)
    }

    @Test func splitsAtMaxBatchSize() async throws {
        HostStub.serve(host, echoPriceGuides)
        let cache = makeCache(batchSize: 3)
        let result = await cache.priceGuides(for: keys(7))
        #expect(result.count == 7)
        #expect(batchSizes(host).reduce(0, +) == 7 && batchSizes(host).allSatisfy { $0 <= 3 })
    }

    @Test func separatesVatTypes() async throws {
        HostStub.serve(host, echoPriceGuides)
        let cache = makeCache()
        let result = await cache.priceGuides(for: keys(2) + keys(3, vat: .norway))
        #expect(result.count == 5)
        #expect(batchSizes(host).reduce(0, +) == 5)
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
        let pg = try #require(try await cache.priceGuide(for: key))
        #expect(pg.lastUpdated == clock.now)
        _ = try await cache.priceGuide(for: key)
        #expect(HostStub.requests(host).count == 1)

        let reopened = makeCache(url, clock)
        #expect(await reopened.cachedPriceGuide(for: key) == pg)
        clock.advance(days: 9)
        _ = try await reopened.priceGuide(for: key)
        #expect(HostStub.requests(host).count == 1)
        clock.advance(days: 2)
        let updated = try #require(try await reopened.priceGuide(for: key))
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
        cache.setProvider(provider("new"))
        _ = try await cache.priceGuide(for: keys(1)[0])
        #expect(HostStub.requests(host).first?.0.url?.query()?.contains("api_key=new") == true)
    }

}
