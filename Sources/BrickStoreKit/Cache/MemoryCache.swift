/// A cost-limited LRU cache. Not thread-safe: owned by an actor.
struct MemoryCache<Key: Hashable, Value> {
    private struct Slot {
        var value: Value
        var cost: Int
        var tick: UInt64
    }

    let maxCost: Int
    private(set) var totalCost = 0
    private var slots: [Key: Slot] = [:]
    private var clock: UInt64 = 0

    init(maxCost: Int) { self.maxCost = maxCost }

    var count: Int { slots.count }

    /// Looks a value up and marks it as most recently used.
    mutating func value(for key: Key) -> Value? {
        guard slots[key] != nil else { return nil }
        clock += 1
        slots[key]!.tick = clock
        return slots[key]!.value
    }

    func peek(_ key: Key) -> Value? { slots[key]?.value }

    mutating func insert(_ value: Value, for key: Key, cost: Int = 1) {
        remove(key)
        clock += 1
        slots[key] = Slot(value: value, cost: cost, tick: clock)
        totalCost += cost
        evict()
    }

    mutating func remove(_ key: Key) {
        if let old = slots.removeValue(forKey: key) { totalCost -= old.cost }
    }

    mutating func removeAll() {
        slots.removeAll()
        totalCost = 0
    }

    private mutating func evict() {
        guard totalCost > maxCost else { return }
        // Evict down to 90% in one go, so a full cache doesn't sort on every insert.
        let target = maxCost * 9 / 10
        for (key, slot) in slots.sorted(by: { $0.value.tick < $1.value.tick }) {
            guard totalCost > target else { break }
            slots[key] = nil
            totalCost -= slot.cost
        }
    }
}
