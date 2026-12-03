import Foundation

extension InventoryDocument {
    /// Applies `edit` as one undo step on this document's `UndoManager`, named by `edit.actionName`.
    /// Edits that change nothing leave the undo stack alone. Throws (changing nothing) if the edit
    /// is impossible, e.g. dividing quantities that aren't divisible.
    @discardableResult
    public func apply(_ edit: BrickLink.InventoryEdit) throws -> BrickLink.InventoryEdit.Result {
        guard state == .ready else { return .init() }
        var edited = inventory
        let result = try edit.apply(to: &edited)
        if !result.isEmpty { modify(edit.actionName) { $0 = edited } }
        return result
    }

    /// Dry-runs `edit` on a snapshot of the inventory, off the main actor (see `InventoryEdit.preview(on:scope:)`).
    public func preview(_ edit: BrickLink.InventoryEdit, scope: Set<BrickLink.Lot.ID>? = nil) async throws
        -> BrickLink.InventoryEdit.Preview {
        let inventory = inventory
        return try await Self.preview(edit, on: inventory, scope: scope)
    }

    @concurrent
    private nonisolated static func preview(_ edit: BrickLink.InventoryEdit, on inventory: BrickLink.Inventory,
                                            scope: Set<BrickLink.Lot.ID>?) async throws -> BrickLink.InventoryEdit.Preview {
        try Task.checkCancellation()
        return try edit.preview(on: inventory, scope: scope)
    }

    /// The edit that sets `lots` to `strategy`'s suggested prices. With `cachedOnly`, only price guides already
    /// downloaded are used (for a preview) and lots without one are counted in `uncachedLots` and left out;
    /// otherwise missing guides are fetched first.
    public func suggestedPricesEdit(_ lots: Set<BrickLink.Lot.ID>, strategy: BrickLink.PricingStrategy,
                                    vatType: BrickLink.VatType = .excluded, cachedOnly: Bool,
                                    priceGuides: BrickLink.PriceGuideCache, exchangeRates: ExchangeRates) async throws
        -> (edit: BrickLink.InventoryEdit, uncachedLots: Int) {
        let rate = try usdRate(exchangeRates)
        let keys = priceGuideKeys(lots, vatType: vatType)
        let guides = cachedOnly ? await priceGuides.cachedPriceGuides(for: Set(keys.values))
            : await priceGuides.priceGuides(for: Set(keys.values))
        try Task.checkCancellation()
        let uncached = cachedOnly ? Set(keys.filter { guides[$0.value] == nil }.keys) : []
        let inventory = inventory
        let prices = await Self.suggestedPrices(inventory, lots: lots.subtracting(uncached), guides: guides, strategy: strategy,
                                                vatType: vatType, rate: rate)
        return (.applySuggestedPrices(lots.subtracting(uncached), prices: prices), uncached.count)
    }

    @concurrent
    private nonisolated static func suggestedPrices(_ inventory: BrickLink.Inventory, lots: Set<BrickLink.Lot.ID>,
                                                    guides: [BrickLink.PriceGuide.Key: BrickLink.PriceGuide],
                                                    strategy: BrickLink.PricingStrategy, vatType: BrickLink.VatType,
                                                    rate: Double) async -> [BrickLink.Lot.ID: Double] {
        strategy.suggestedPrices(for: inventory.lots.lazy.filter { lots.contains($0.id) }, guides: guides, vatType: vatType,
                                 currencyRate: rate, currencyCode: inventory.currencyCode)
    }

    /// Compares every lot's price with `strategy` using the price guides already cached (nothing is fetched),
    /// off the main actor. `nil` when there's no exchange rate for the inventory's currency.
    public func marketCheck(strategy: BrickLink.PricingStrategy, threshold: Double, vatType: BrickLink.VatType = .excluded,
                            priceGuides: BrickLink.PriceGuideCache, exchangeRates: ExchangeRates) async -> BrickLink.MarketCheck? {
        guard let rate = try? usdRate(exchangeRates) else { return nil }
        let inventory = inventory
        let keys = Set(inventory.lots.lazy.compactMap { $0.priceGuideKey(vatType: vatType) })
        let guides = await priceGuides.cachedPriceGuides(for: keys)
        return await Self.marketCheck(inventory, guides: guides, strategy: strategy, vatType: vatType, rate: rate, threshold: threshold)
    }

    @concurrent
    private nonisolated static func marketCheck(_ inventory: BrickLink.Inventory, guides: [BrickLink.PriceGuide.Key: BrickLink.PriceGuide],
                                                strategy: BrickLink.PricingStrategy, vatType: BrickLink.VatType, rate: Double,
                                                threshold: Double) async -> BrickLink.MarketCheck {
        BrickLink.MarketCheck(lots: inventory.lots, guides: guides, strategy: strategy, vatType: vatType, currencyRate: rate,
                              currencyCode: inventory.currencyCode, threshold: threshold)
    }

    /// Downloads the price guides `lots` need (those not current yet) ahead of an edit, so applying it is instant.
    /// `progress` gets the number of lots whose guide is available, at most about once a second and once at the end.
    /// Cancelling stops waiting; fetches shared with other callers carry on for them.
    public func prefetchPriceGuides(_ lots: Set<BrickLink.Lot.ID>, vatType: BrickLink.VatType = .excluded,
                                    priceGuides: BrickLink.PriceGuideCache,
                                    progress: (_ ready: Int) -> Void) async {
        let keys = priceGuideKeys(lots, vatType: vatType)
        var lotsByKey: [BrickLink.PriceGuide.Key: Int] = [:]
        for key in keys.values { lotsByKey[key, default: 0] += 1 }
        let cached = await priceGuides.cachedPriceGuides(for: lotsByKey.keys)
        var ready = 0
        var pending: [BrickLink.PriceGuide.Key] = []
        for (key, count) in lotsByKey {
            if let pg = cached[key], await !priceGuides.isUpdateNeeded(pg) { ready += count } else { pending.append(key) }
        }
        progress(ready)
        var last = ContinuousClock.now
        await withTaskGroup(of: BrickLink.PriceGuide.Key?.self) { group in
            for key in pending {
                group.addTask { (try? await priceGuides.priceGuide(for: key)) == nil ? nil : key }
            }
            for await key in group {
                if let key { ready += lotsByKey[key] ?? 0 }
                if ContinuousClock.now - last > .seconds(1) { last = .now; progress(ready) }
            }
        }
        progress(ready)
    }

    /// The price guide keys of the lots that have an item.
    private func priceGuideKeys(_ lots: Set<BrickLink.Lot.ID>, vatType: BrickLink.VatType)
        -> [BrickLink.Lot.ID: BrickLink.PriceGuide.Key] {
        var keys: [BrickLink.Lot.ID: BrickLink.PriceGuide.Key] = [:]
        for lot in inventory.lots where lots.contains(lot.id) {
            keys[lot.id] = lot.priceGuideKey(vatType: vatType)
        }
        return keys
    }

    private func usdRate(_ exchangeRates: ExchangeRates) throws -> Double {
        let code = inventory.currencyCode
        guard let rate = exchangeRates.rate(for: code) else { throw BrickLink.InventoryEditError.invalidExchangeRate(code) }
        return rate
    }

    /// Converts all prices into `currencyCode` with the current exchange rates (`changeCurrency`).
    @discardableResult
    public func changeCurrency(to currencyCode: String, exchangeRates: ExchangeRates) throws -> BrickLink.InventoryEdit.Result {
        try apply(changeCurrencyEdit(to: currencyCode, exchangeRates: exchangeRates))
    }

    /// The edit `changeCurrency(to:exchangeRates:)` applies, e.g. to preview it.
    public func changeCurrencyEdit(to currencyCode: String, exchangeRates: ExchangeRates) throws -> BrickLink.InventoryEdit {
        // Legacy files hold USD prices whatever they say.
        let from = inventory.isLegacyCurrency ? "USD" : inventory.currencyCode
        guard let rate = exchangeRates.crossRate(from: from, to: currencyCode) else {
            throw BrickLink.InventoryEditError.invalidExchangeRate(exchangeRates.rate(for: from) == nil ? from : currencyCode)
        }
        return .changeCurrency(to: currencyCode, rate: rate)
    }
}

extension BrickLink.InventoryEdit {
    /// Applies the edit to `inventory` (same as `inventory.apply(self)`).
    @discardableResult
    public func apply(to inventory: inout BrickLink.Inventory) throws -> Result {
        try inventory.apply(self)
    }
}
