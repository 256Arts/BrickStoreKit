import Foundation

extension BrickLink {
    /// Which VAT BrickLink folds into price guide prices (`vat_type` of the affiliate API).
    public enum VatType: Int, CaseIterable, Codable, Hashable, Sendable {
        case excluded = 0
        case eu = 1
        case norway = 2
        case uk = 3
    }

    /// BrickLink sales statistics for one item and color: the last six months of sales and the lots
    /// currently for sale, each for new and used. All prices are in USD.
    public struct PriceGuide: Hashable, Sendable {
        public enum Time: String, CaseIterable, Codable, Hashable, Sendable {
            /// Sold during the last six months.
            case pastSix
            /// Currently for sale.
            case current
        }

        public enum PriceType: String, CaseIterable, Codable, Hashable, Sendable {
            case lowest, average, quantityAverage, highest
        }

        public struct Key: Hashable, Sendable, CustomStringConvertible {
            public var itemTypeID: Character
            public var itemID: String
            public var colorID: UInt32
            public var vatType: VatType

            public init(itemTypeID: Character, itemID: String, colorID: UInt32, vatType: VatType = .excluded) {
                self.itemTypeID = itemTypeID
                self.itemID = itemID
                self.colorID = colorID
                self.vatType = vatType
            }

            /// Item types without colors use color 0 ("not applicable").
            public init?(item: Item, color: Color?, vatType: VatType = .excluded) {
                guard let typeID = item.itemTypeID else { return nil }
                let colorID = color?.id ?? 0
                self.init(itemTypeID: typeID, itemID: item.id, colorID: colorID == Color.invalidID ? 0 : colorID, vatType: vatType)
            }

            /// Disk cache id: `P3001@5@<vat>`.
            var cacheID: String { "\(itemTypeID)\(itemID)@\(colorID)@\(vatType.rawValue)" }

            public var description: String { cacheID }
        }

        /// One cell of the price guide.
        public struct Stats: Hashable, Sendable, Codable {
            /// Number of lots (sales or listings).
            public var lots: Int
            /// Number of items over all lots.
            public var quantity: Int
            public var lowest: Double
            /// Average price per lot.
            public var average: Double
            /// Average price per item (quantity weighted).
            public var quantityAverage: Double
            public var highest: Double

            public init(lots: Int = 0, quantity: Int = 0, lowest: Double = 0, average: Double = 0,
                        quantityAverage: Double = 0, highest: Double = 0) {
                self.lots = lots
                self.quantity = quantity
                self.lowest = lowest
                self.average = average
                self.quantityAverage = quantityAverage
                self.highest = highest
            }

            public subscript(price: PriceType) -> Double {
                switch price {
                case .lowest: lowest
                case .average: average
                case .quantityAverage: quantityAverage
                case .highest: highest
                }
            }

            public var isEmpty: Bool { lots == 0 && quantity == 0 }

            enum CodingKeys: String, CodingKey { case lots = "l", quantity = "q", lowest = "min", average = "avg", quantityAverage = "qavg", highest = "max" }
        }

        public struct Data: Hashable, Sendable, Codable {
            public var pastSixNew = Stats(), pastSixUsed = Stats(), currentNew = Stats(), currentUsed = Stats()

            public init() {}

            public subscript(time: Time, condition: Condition) -> Stats {
                get {
                    switch (time, condition) {
                    case (.pastSix, .new): pastSixNew
                    case (.pastSix, .used), (.pastSix, .any): pastSixUsed
                    case (.current, .new): currentNew
                    case (.current, .used), (.current, .any): currentUsed
                    }
                }
                set {
                    switch (time, condition) {
                    case (.pastSix, .new): pastSixNew = newValue
                    case (.pastSix, .used), (.pastSix, .any): pastSixUsed = newValue
                    case (.current, .new): currentNew = newValue
                    case (.current, .used), (.current, .any): currentUsed = newValue
                    }
                }
            }

            /// Nobody sold or listed this item and color.
            public var isEmpty: Bool { pastSixNew.isEmpty && pastSixUsed.isEmpty && currentNew.isEmpty && currentUsed.isEmpty }
        }

        public let key: Key
        public let data: Data
        /// When this price guide was fetched.
        public let lastUpdated: Date

        public init(key: Key, data: Data, lastUpdated: Date) {
            self.key = key
            self.data = data
            self.lastUpdated = lastUpdated
        }

        public subscript(time: Time, condition: Condition) -> Stats { data[time, condition] }

        public func price(_ time: Time, _ condition: Condition, _ price: PriceType) -> Double {
            data[time, condition][price]
        }
    }
}

// MARK: - Affiliate API

extension BrickLink.PriceGuide {
    /// BrickLink's affiliate price guide batch endpoint, as used by `BatchedAffiliateAPIPGRetriever`.
    enum BatchAPI {
        static let endpoint = URL(string: "https://api.bricklink.com/api/affiliate/v1/price_guide_batch")!
        static let maxBatchSize = 500
        /// How long a request may wait for others to join its batch.
        static let maxBatchAge: Duration = .milliseconds(100)

        static func itemType(_ id: Character) -> String? {
            switch id {
            case "B": "BOOK"
            case "C": "CATALOG"
            case "G": "GEAR"
            case "I": "INSTRUCTION"
            case "M": "MINIFIG"
            case "O": "ORIGINAL_BOX"
            case "P": "PART"
            case "S": "SET"
            default: nil
            }
        }

        static func itemTypeID(_ apiType: String) -> Character? {
            ["B", "C", "G", "I", "M", "O", "P", "S"].first { itemType($0) == apiType }
        }

        /// All keys must share one VAT type.
        static func request(for keys: [Key], apiKey: String) throws -> URLRequest {
            precondition(Set(keys.map(\.vatType)).count <= 1, "a batch has a single VAT type")
            var url = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)!
            url.queryItems = [
                .init(name: "currency_code", value: "USD"),
                .init(name: "precision", value: "4"),
                .init(name: "vat_type", value: String(keys.first?.vatType.rawValue ?? 0)),
                .init(name: "api_key", value: apiKey),
            ]
            let body: [[String: Any]] = keys.map { key in
                ["color_id": Int(key.colorID), "item": ["no": key.itemID, "type": itemType(key.itemTypeID) ?? ""]]
            }
            var request = URLRequest(url: url.url!)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
            return request
        }

        /// Parses a batch reply. Entries for keys that weren't asked for are skipped, keys without a
        /// reply are simply missing from the result.
        static func parse(_ json: Foundation.Data, vatType: BrickLink.VatType) throws -> [Key: Data] {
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

            var result: [Key: Data] = [:]
            for entry in entries {
                guard let item = entry["item"] as? [String: Any],
                      let itemID = item["no"] as? String,
                      let typeID = (item["type"] as? String).flatMap(itemTypeID) else { continue }
                let key = Key(itemTypeID: typeID, itemID: itemID, colorID: UInt32(clamping: int(entry["color_id"])), vatType: vatType)

                var data = Data()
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
        private static func stats(_ value: Any?) -> Stats {
            guard let obj = value as? [String: Any] else { return Stats() }
            let lots = int(obj["total_quantity"])
            let quantity = int(obj["unit_quantity"])
            return Stats(lots: lots,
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
}
