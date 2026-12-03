import Foundation
import Observation

/// Which lots of each received order have been picked, by order ID, kept in iCloud key-value storage
/// so picking on one device shows on the others (last write per order wins).
///
/// Lots are identified by their position in the order (`Order.inventory`'s lot order), which comes from
/// BrickLink's order XML and is the same on every device. An order whose lots are all picked is
/// *picked* — a local state BrickLink doesn't know about (see `Order.Step`).
@MainActor @Observable
public final class PickProgress {
    public struct Entry: Codable, Hashable, Sendable {
        /// Positions of the picked lots.
        public var picked: Set<Int>
        /// The order's lot count when last picked.
        public var lotCount: Int
        public var updated: Date
        /// Units picked so far of lots that are only partly picked (absent = none).
        public var partial: [Int: Int]? = nil

        public var isComplete: Bool { lotCount > 0 && picked.count >= lotCount }
    }

    /// Entries untouched for this long are dropped (key-value storage holds at most 1024 keys).
    public static let retention: TimeInterval = 120 * 86_400
    static let keyPrefix = "pick."

    public private(set) var entries: [String: Entry] = [:]
    @ObservationIgnored private let store: any PickProgressStore

    /// - Parameter store: iCloud key-value storage by default; tests and screenshot runs pass a
    ///   `UserDefaults`-backed store.
    public init(store: any PickProgressStore = UbiquitousPickProgressStore()) {
        self.store = store
        reload(keys: nil)
        for (orderID, entry) in entries where entry.updated.timeIntervalSinceNow < -Self.retention {
            set(nil, for: orderID)
        }
        store.observeExternalChanges { [weak self] keys in self?.reload(keys: keys) }
    }

    public func entry(for orderID: String) -> Entry? { entries[orderID] }

    public func picked(in orderID: String) -> Set<Int> { entries[orderID]?.picked ?? [] }

    /// Whether every lot of the order has been picked.
    public func isComplete(_ orderID: String) -> Bool { entries[orderID]?.isComplete ?? false }

    /// Picks or unpicks the lot at `position` of an order with `lotCount` lots.
    public func toggle(_ position: Int, in orderID: String, lotCount: Int) {
        var picked = picked(in: orderID)
        if picked.remove(position) == nil { picked.insert(position) }
        setPicked(picked, in: orderID, lotCount: lotCount)
    }

    /// Units picked of the lot at `position`: 0 clears it, `quantity` or more picks it, in between is partial.
    public func setCount(_ count: Int, of quantity: Int, at position: Int, in orderID: String, lotCount: Int) {
        var picked = picked(in: orderID)
        var partial = entries[orderID]?.partial ?? [:]
        partial[position] = nil
        if count >= quantity { picked.insert(position) } else {
            picked.remove(position)
            if count > 0 { partial[position] = count }
        }
        let valid = 0 ..< lotCount
        picked = picked.filter(valid.contains)
        partial = partial.filter { valid.contains($0.key) }
        set(picked.isEmpty && partial.isEmpty ? nil
            : Entry(picked: picked, lotCount: lotCount, updated: .now, partial: partial.isEmpty ? nil : partial), for: orderID)
    }

    /// Units picked of the lot at `position`, given its `quantity`.
    public func count(at position: Int, quantity: Int, in orderID: String) -> Int {
        guard let entry = entries[orderID] else { return 0 }
        if entry.picked.contains(position) { return quantity }
        return min(entry.partial?[position] ?? 0, quantity)
    }

    public func setPicked(_ picked: Set<Int>, in orderID: String, lotCount: Int) {
        let picked = picked.filter { (0 ..< lotCount).contains($0) }
        let partial = (entries[orderID]?.partial ?? [:]).filter { !picked.contains($0.key) && (0 ..< lotCount).contains($0.key) }
        set(picked.isEmpty && partial.isEmpty ? nil
            : Entry(picked: picked, lotCount: lotCount, updated: .now, partial: partial.isEmpty ? nil : partial), for: orderID)
    }

    public func reset(_ orderID: String) { set(nil, for: orderID) }

    private func set(_ entry: Entry?, for orderID: String) {
        entries[orderID] = entry
        store.set(entry.flatMap { try? JSONEncoder().encode($0) }, forKey: Self.keyPrefix + orderID)
    }

    /// Reads `keys` (all of ours when `nil`) from the store.
    private func reload(keys: [String]?) {
        for key in keys ?? store.keys where key.hasPrefix(Self.keyPrefix) {
            let orderID = String(key.dropFirst(Self.keyPrefix.count))
            entries[orderID] = store.data(forKey: key).flatMap { try? JSONDecoder().decode(Entry.self, from: $0) }
        }
    }
}

/// Where `PickProgress` keeps its entries.
@MainActor
public protocol PickProgressStore: AnyObject {
    var keys: [String] { get }
    func data(forKey key: String) -> Data?
    /// `nil` removes the key.
    func set(_ data: Data?, forKey key: String)
    /// Calls `handler` with the keys another device changed (`nil` = reload everything).
    func observeExternalChanges(_ handler: @escaping @MainActor ([String]?) -> Void)
}

/// iCloud key-value storage (`NSUbiquitousKeyValueStore`); works locally until iCloud is available.
@MainActor
public final class UbiquitousPickProgressStore: PickProgressStore {
    private let store = NSUbiquitousKeyValueStore.default
    private var observer: (any NSObjectProtocol)?

    public init() { store.synchronize() }

    public var keys: [String] { Array(store.dictionaryRepresentation.keys) }
    public func data(forKey key: String) -> Data? { store.data(forKey: key) }

    public func set(_ data: Data?, forKey key: String) {
        if let data { store.set(data, forKey: key) } else { store.removeObject(forKey: key) }
    }

    public func observeExternalChanges(_ handler: @escaping @MainActor ([String]?) -> Void) {
        observer = NotificationCenter.default.addObserver(forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
                                                          object: store, queue: .main) { note in
            let keys = note.userInfo?[NSUbiquitousKeyValueStoreChangedKeysKey] as? [String]
            MainActor.assumeIsolated { handler(keys) }
        }
    }
}

/// A `UserDefaults` domain, for tests and screenshot runs.
@MainActor
public final class DefaultsPickProgressStore: PickProgressStore {
    private let defaults: UserDefaults

    public init(defaults: UserDefaults) { self.defaults = defaults }

    public var keys: [String] { Array(defaults.dictionaryRepresentation().keys) }
    public func data(forKey key: String) -> Data? { defaults.data(forKey: key) }
    public func set(_ data: Data?, forKey key: String) { defaults.set(data, forKey: key) }
    public func observeExternalChanges(_ handler: @escaping @MainActor ([String]?) -> Void) {}
}
