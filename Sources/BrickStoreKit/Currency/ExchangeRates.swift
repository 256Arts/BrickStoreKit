import Foundation
import Observation

/// Currency exchange rates relative to the US dollar, from the European Central Bank and FloatRates
/// (`Currency`). The last successful download is cached on disk, so rates work offline.
@MainActor @Observable
public final class ExchangeRates {
    public enum Provider: String, CaseIterable, Codable, Sendable {
        case ecb
        case floatRates

        public var name: String {
            switch self {
            case .ecb: "European Central Bank"
            case .floatRates: "FloatRates"
            }
        }

        public var homepage: URL {
            switch self {
            case .ecb: URL(string: "https://www.ecb.europa.eu/")!
            case .floatRates: URL(string: "https://www.floatrates.com/")!
            }
        }

        var feed: URL {
            switch self {
            case .ecb: URL(string: "https://www.ecb.europa.eu/stats/eurofxref/eurofxref-daily.xml")!
            case .floatRates: URL(string: "https://www.floatrates.com/daily/usd.xml")!
            }
        }
    }

    public enum RatesError: LocalizedError, Sendable {
        case invalidFeed(String)
        case allFailed([String])

        public var errorDescription: String? {
            switch self {
            case let .invalidFeed(reason): String(localized: "Invalid exchange rate data: \(reason)")
            case let .allFailed(reasons): String(localized: "Failed to download exchange rates. \(reasons.joined(separator: " "))")
            }
        }
    }

    /// Units of each currency per US dollar, by provider. A currency appears under one provider only.
    public internal(set) var rates: [Provider: [String: Double]] = [:]
    public private(set) var lastUpdate: Date?

    @ObservationIgnored private let fileURL: URL?
    @ObservationIgnored private let session: URLSession
    @ObservationIgnored private var updateTask: Task<Void, any Error>?

    public static var defaultFileURL: URL {
        URL.cachesDirectory.appending(path: "BrickStoreKit/ExchangeRates.plist")
    }

    /// - Parameter fileURL: Where rates are cached; `nil` keeps them in memory only.
    public init(fileURL: URL? = ExchangeRates.defaultFileURL, session: URLSession = .shared) {
        self.fileURL = fileURL
        self.session = session
        if let fileURL, let data = try? Data(contentsOf: fileURL),
           let stored = try? PropertyListDecoder().decode(Stored.self, from: data) {
            rates = stored.rates
            lastUpdate = stored.lastUpdate
        }
    }

    /// Units of `currencyCode` per US dollar; `nil` if unknown.
    public func rate(for currencyCode: String) -> Double? {
        if currencyCode == "USD" { return 1 }
        for provider in Provider.allCases {
            if let rate = rates[provider]?[currencyCode] { return rate }
        }
        return nil
    }

    /// The factor converting `from` amounts into `to` amounts.
    public func crossRate(from: String, to: String) -> Double? {
        guard let f = rate(for: from), let t = rate(for: to) else { return nil }
        return from == to ? 1 : t / f
    }

    /// Every currency with a rate, sorted (always includes USD).
    public var currencyCodes: [String] {
        Set(rates.values.flatMap(\.keys)).union(["USD"]).sorted()
    }

    public func provider(for currencyCode: String) -> Provider? {
        Provider.allCases.first { rates[$0]?[currencyCode] != nil }
    }

    /// Downloads unless the rates are younger than `maxAge`.
    public func updateIfNeeded(maxAge: TimeInterval = 86_400) async throws {
        if let lastUpdate, -lastUpdate.timeIntervalSinceNow < maxAge { return }
        try await update()
    }

    /// Downloads all feeds. One failing feed keeps its cached rates; throws only if all fail.
    public func update() async throws {
        if let updateTask { return try await updateTask.value }
        let task = Task { try await performUpdate() }
        updateTask = task
        defer { updateTask = nil }
        try await task.value
    }

    private func performUpdate() async throws {
        let session = session
        var fetched: [Provider: [String: Double]] = [:]
        var failures: [String] = []
        await withTaskGroup(of: (Provider, Result<[String: Double], any Error>).self) { group in
            for provider in Provider.allCases {
                group.addTask {
                    do {
                        let (data, response) = try await session.data(from: provider.feed)
                        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                            throw RatesError.invalidFeed("HTTP \(http.statusCode)")
                        }
                        return (provider, .success(try Self.parse(data, provider: provider)))
                    } catch {
                        return (provider, .failure(error))
                    }
                }
            }
            for await (provider, result) in group {
                switch result {
                case let .success(rates): fetched[provider] = rates
                case let .failure(error): failures.append("\(provider.name): \(error.localizedDescription)")
                }
            }
        }
        guard !fetched.isEmpty else { throw RatesError.allFailed(failures) }
        rates = Self.merge(cached: rates, fetched: fetched)
        lastUpdate = .now
        save()
    }

    /// Feeds refreshed now claim currencies first; each currency goes to one provider. RUB and BYN
    /// are dropped, as upstream.
    nonisolated static func merge(cached: [Provider: [String: Double]], fetched: [Provider: [String: Double]]) -> [Provider: [String: Double]] {
        var all = cached.merging(fetched) { _, new in new }
        let order = Provider.allCases.filter { fetched[$0] != nil } + Provider.allCases.filter { fetched[$0] == nil }
        var seen: Set<String> = ["RUB", "BYN"]
        for provider in order {
            guard let rates = all[provider] else { continue }
            all[provider] = rates.filter { seen.insert($0.key).inserted }
        }
        return all
    }

    func save() {
        guard let fileURL else { return }
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? PropertyListEncoder().encode(Stored(rates: rates, lastUpdate: lastUpdate)) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }

    private struct Stored: Codable {
        var rates: [Provider: [String: Double]]
        var lastUpdate: Date?
    }

    // MARK: Parsing

    /// Parses a feed into units per US dollar.
    nonisolated static func parse(_ data: Data, provider: Provider) throws -> [String: Double] {
        let parser = FeedParser(provider: provider)
        let xml = XMLParser(data: data)
        xml.delegate = parser
        guard xml.parse() else {
            throw RatesError.invalidFeed(xml.parserError?.localizedDescription ?? "XML error")
        }
        var rates = parser.rates
        switch provider {
        case .ecb:
            // ECB rates are per euro.
            guard let usd = rates["USD"], usd > 0 else { throw RatesError.invalidFeed("missing USD rate in ECB data") }
            let eurPerUSD = 1 / usd
            rates = rates.mapValues { $0 * eurPerUSD }
            rates["EUR"] = eurPerUSD
        case .floatRates:
            if !rates.isEmpty { rates["USD"] = 1 }
        }
        guard !rates.isEmpty else { throw RatesError.invalidFeed("no currency data found") }
        return rates
    }

    private final class FeedParser: NSObject, XMLParserDelegate {
        let provider: Provider
        var rates: [String: Double] = [:]
        private var element = ""
        private var code = "", rate = ""

        init(provider: Provider) { self.provider = provider }

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                    attributes: [String: String] = [:]) {
            element = name
            switch (provider, name) {
            case (.ecb, "Cube"):
                if let code = attributes["currency"], let rate = attributes["rate"].flatMap(Double.init) { add(code, rate) }
            case (.floatRates, "item"):
                code = ""
                rate = ""
            default: break
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            guard provider == .floatRates else { return }
            if element == "targetCurrency" { code += string }
            if element == "exchangeRate" { rate += string }
        }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            element = ""
            if provider == .floatRates, name == "item" {
                add(code.trimmingCharacters(in: .whitespacesAndNewlines),
                    Double(rate.trimmingCharacters(in: .whitespacesAndNewlines).replacing(",", with: "")) ?? 0)
            }
        }

        private func add(_ code: String, _ rate: Double) {
            if code.count == 3, rate > 0, rate.isFinite { rates[code] = rate }
        }
    }
}
