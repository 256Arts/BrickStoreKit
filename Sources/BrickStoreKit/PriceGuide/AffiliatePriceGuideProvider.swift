import BrickCore
import Foundation

/// Price guides from BrickLink's affiliate batch endpoint, with the key BrickStore's catalog ships
/// (`BrickStoreCatalogSource.apiKeys(forCatalogAt:)["affiliate"]`). Up to 500 per request, as
/// `BatchedAffiliateAPIPGRetriever`. API naming trap: `total_quantity` = lots, `unit_quantity` = items.
public struct AffiliatePriceGuideProvider: BrickLink.PriceGuideProvider {
    public let apiKey: String
    public let session: URLSession
    public let maxBatchSize: Int
    public let maxBatchAge: Duration

    public init(apiKey: String, session: URLSession = .shared, maxBatchSize: Int = 500, maxBatchAge: Duration = .milliseconds(100)) {
        self.apiKey = apiKey
        self.session = session
        self.maxBatchSize = maxBatchSize
        self.maxBatchAge = maxBatchAge
    }

    public func priceGuides(for keys: [BrickLink.PriceGuide.Key], vatType: BrickLink.VatType) async throws -> [BrickLink.PriceGuide.Key: BrickLink.PriceGuide.Data] {
        let request = try Self.request(for: keys, apiKey: apiKey)
        let (body, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw BrickLink.FetchError.http(status) }
        return try Self.parse(body, vatType: vatType)
    }

    static let endpoint = URL(string: "https://api.bricklink.com/api/affiliate/v1/price_guide_batch")!
    
    /// All keys must share one VAT type.
    static func request(for keys: [BrickLink.PriceGuide.Key], apiKey: String) throws -> URLRequest {
        precondition(Set(keys.map(\.vatType)).count <= 1, "a batch has a single VAT type")
        var url = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)!
        url.queryItems = [
            .init(name: "currency_code", value: "USD"),
            .init(name: "precision", value: "4"),
            .init(name: "vat_type", value: String(keys.first?.vatType.rawValue ?? 0)),
            .init(name: "api_key", value: apiKey),
        ]
        let body: [[String: Any]] = keys.map { key in
            ["color_id": Int(key.colorID), "item": ["no": key.itemID, "type": BrickLink.apiItemType(key.itemTypeID) ?? ""]]
        }
        var request = URLRequest(url: url.url!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        return request
    }

    /// Parses a batch reply. Entries for keys that weren't asked for are skipped, keys without a
    /// reply are simply missing from the result.
    static func parse(_ json: Foundation.Data, vatType: BrickLink.VatType) throws -> [BrickLink.PriceGuide.Key: BrickLink.PriceGuide.Data] {
        guard let root = try? JSONSerialization.jsonObject(with: json) as? [String: Any] else {
            throw BrickLink.FetchError.invalidData("price guide reply is not a JSON object")
        }
        guard let meta = root["meta"] as? [String: Any] else {
            throw BrickLink.FetchError.invalidData("price guide reply has no meta object")
        }
        let code = int(meta["code"])
        let description = meta["description"] as? String ?? ""
        let message = meta["message"] as? String ?? ""
        guard code == 200, description == "OK", message == "OK" else {
            throw BrickLink.FetchError.api("bad request (\(code)). \(description): \(message)")
        }
        guard let entries = root["data"] as? [[String: Any]] else {
            throw BrickLink.FetchError.invalidData("price guide reply has no data array")
        }

        var result: [BrickLink.PriceGuide.Key: BrickLink.PriceGuide.Data] = [:]
        for entry in entries {
            guard let item = entry["item"] as? [String: Any],
                  let itemID = item["no"] as? String,
                  let typeName = item["type"] as? String, let typeID = BrickLink.itemTypeID(apiItemType: typeName) else { continue }
            let key = BrickLink.PriceGuide.Key(itemTypeID: typeID, itemID: itemID, colorID: UInt32(clamping: int(entry["color_id"])), vatType: vatType)

            var data = BrickLink.PriceGuide.Data()
            data[.current, .new] = stats(entry["inventory_new"])
            data[.current, .used] = stats(entry["inventory_used"])
            data[.pastSix, .new] = stats(entry["ordered_new"])
            data[.pastSix, .used] = stats(entry["ordered_used"])
            result[key] = data
        }
        return result
    }

    /// Note the API's naming: `total_quantity` is the number of lots, `unit_quantity` the number of
    /// items, and the averages come as sums.
    private static func stats(_ value: Any?) -> BrickLink.PriceGuide.Stats {
        guard let obj = value as? [String: Any] else { return BrickLink.PriceGuide.Stats() }
        let lots = int(obj["total_quantity"])
        let quantity = int(obj["unit_quantity"])
        return BrickLink.PriceGuide.Stats(lots: lots,
                                          quantity: quantity,
                                          lowest: double(obj["min_price"]),
                                          average: lots > 0 ? double(obj["total_price"]) / Double(lots) : 0,
                                          quantityAverage: quantity > 0 ? double(obj["total_qty_price"]) / Double(quantity) : 0,
                                          highest: double(obj["max_price"]))
    }

    // Prices arrive as strings ("0.1234"); be lenient about numbers either way.
    private static func double(_ v: Any?) -> Double {
        switch v {
        case let s as String: Double(s) ?? 0
        case let n as NSNumber: n.doubleValue
        default: 0
        }
    }

    private static func int(_ v: Any?) -> Int {
        switch v {
        case let n as NSNumber: n.intValue
        case let s as String: Int(s) ?? 0
        default: 0
        }
    }
}
