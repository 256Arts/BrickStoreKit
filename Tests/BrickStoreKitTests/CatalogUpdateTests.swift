import Compression
import CryptoKit
import Foundation
import Testing
@testable import BrickCore
@testable import BrickInventoryTools
@testable import BrickStoreKit

/// Serves canned responses; tests run serialized so a static handler is fine.
final class StubProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((URLRequest) -> (Int, [String: String], Data))?
    nonisolated(unsafe) static var requests: [URLRequest] = []
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.requests.append(request)
        let (code, headers, body) = Self.handler!(request)
        let response = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

func packed(_ payload: Data, corruptHash: Bool = false) throws -> Data {
    var out = Data(SHA512.hash(data: payload))
    if corruptHash { out[0] ^= 0xff }
    var compressed = Data()
    let filter = try OutputFilter(.compress, using: .lzma) { if let d = $0 { compressed.append(d) } }
    try filter.write(payload)
    try filter.finalize()
    return out + compressed
}

@Suite(.serialized) struct CatalogUpdateTests {
    let dir = URL.temporaryDirectory.appending(path: "BSKUpdate-\(UUID().uuidString)")
    let remote = URL(string: "https://example.test/db.lzma")!
    var file: URL { dir.appending(path: "db") }
    var etagURL: URL { dir.appending(path: "db.db.lzma.etag") }
    let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.protocolClasses = [StubProtocol.self]
        return URLSession(configuration: c)
    }()

    func serve(_ body: Data, code: Int = 200, headers: [String: String] = ["ETag": "\"v1\"", "Last-Modified": "Mon, 01 Jan 2026 00:00:00 GMT"]) {
        StubProtocol.requests = []
        StubProtocol.handler = { _ in (code, headers, body) }
    }

    /// Downloads, unpacks and installs `remote` as `file`, without checking that it's a database.
    func update() async throws -> BrickLink.CatalogUpdateResult {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let partial = dir.appending(path: ".db.partial")
        defer { try? FileManager.default.removeItem(at: partial) }
        return try await ConditionalDownload(remote: remote, fileURL: file).run(force: false, session: session) { lzma in
            try BrickStoreCatalogSource.decompress(from: lzma, to: partial)
            try ConditionalDownload.replace(file, with: partial) { _ in }
        }
    }

    @Test func installsAndStoresValidators() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        serve(try packed(Data("one".utf8)))
        let r = try await update()
        #expect(r == .updated)
        #expect(try Data(contentsOf: file) == Data("one".utf8))
        #expect(try String(contentsOf: etagURL, encoding: .utf8) == "\"v1\"")
    }

    @Test func conditionalRequestAndNotModified() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        serve(try packed(Data("one".utf8)))
        _ = try await update()
        serve(Data(), code: 304)
        let r = try await update()
        #expect(r == .notModified)
        let req = try #require(StubProtocol.requests.last)
        #expect(req.value(forHTTPHeaderField: "If-None-Match") == "\"v1\"")
        #expect(req.value(forHTTPHeaderField: "If-Modified-Since") == "Mon, 01 Jan 2026 00:00:00 GMT")
    }

    @Test func swapReplacesOldFile() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        serve(try packed(Data("one".utf8)))
        _ = try await update()
        serve(try packed(Data("two".utf8)), headers: ["ETag": "\"v2\""])
        _ = try await update()
        #expect(try Data(contentsOf: file) == Data("two".utf8))
        #expect(!FileManager.default.fileExists(atPath: dir.appending(path: "db.db.lzma.lastmodified").path))
    }

    @Test func failuresKeepOldCatalog() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        serve(try packed(Data("one".utf8)))
        _ = try await update()

        serve(try packed(Data("bad".utf8), corruptHash: true), headers: ["ETag": "\"v2\""])
        await #expect(throws: BrickStoreDatabase.Error.self) { _ = try await update() }
        serve(Data(), code: 500)
        await #expect(throws: BrickLink.CatalogError.self) { _ = try await update() }
        // Not a BrickStore database: the source rejects it before the swap.
        serve(try packed(Data("not a database".utf8)), headers: ["ETag": "\"v3\""])
        await #expect(throws: BrickStoreDatabase.Error.self) {
            _ = try await BrickStoreCatalogSource(remote: remote).update(catalogAt: file, force: false, session: session)
        }
        #expect(try Data(contentsOf: file) == Data("one".utf8))
        #expect(try String(contentsOf: etagURL, encoding: .utf8) == "\"v1\"")
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".partial") }
        #expect(leftovers.isEmpty)
    }

    /// A real download: BrickStore's database converted and installed with its API keys.
    @Test func sourceConvertsDatabase() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let database = try Data(contentsOf: try await Fixture.database.value)
        serve(try packed(database))
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appending(path: BrickLink.Catalog.fileName)
        let r = try await BrickStoreCatalogSource(remote: remote).update(catalogAt: url, force: false, session: session)
        #expect(r == .updated)
        let catalog = try BrickLink.Catalog(contentsOf: url)
        #expect(catalog.item(typeID: "P", id: "3001")?.name == "Brick 2 x 4")
        #expect(BrickStoreCatalogSource.apiKeys(forCatalogAt: url)["affiliate"] != nil)
    }

    @MainActor @Test func storeKeepsOldCatalogOnFailedUpdate() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let (real, realURL) = try await Fixture.catalog.value
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = CatalogStore(source: BrickStoreCatalogSource(remote: remote), directory: dir, session: session)
        try FileManager.default.copyItem(at: realURL, to: store.fileURL)
        serve(Data(), code: 500)
        store.start()
        #expect(store.state != .loading || store.catalog != nil)
        await store.checkForUpdates().value
        guard case .error = store.state else { Issue.record("expected error, got \(store.state)"); return }
        #expect(store.catalog?.items.count == real.items.count)
        #expect(store.lastUpdated != nil)

        serve(Data(), code: 304)
        await store.checkForUpdates().value
        #expect(store.state == .ready)
        #expect(store.lastChecked != nil)
    }
}
