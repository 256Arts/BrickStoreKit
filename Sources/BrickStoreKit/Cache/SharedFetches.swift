import Foundation
import Synchronization

/// Runs at most one fetch per key and hands its result to every concurrent caller.
///
/// Cancelling a caller only detaches that caller (it gets a `CancellationError` right away); the
/// shared work is cancelled once nobody is waiting for it anymore.
final class SharedFetches<Key: Hashable & Sendable, Value: Sendable>: Sendable {
    private typealias Waiter = CheckedContinuation<Value, any Error>

    private struct Fetch {
        let id: UInt64
        var task: Task<Void, Never>?
        var waiters: [UInt64: Waiter] = [:]
    }

    private struct State {
        var fetches: [Key: Fetch] = [:]
        var cancelledEarly: Set<UInt64> = []
        var nextID: UInt64 = 0
        mutating func makeID() -> UInt64 { nextID += 1; return nextID }
    }

    private let state = Mutex(State())

    /// Keys with a fetch in progress.
    var activeKeys: Set<Key> { state.withLock { Set($0.fetches.keys) } }

    func value(for key: Key, fetch: @escaping @Sendable () async throws -> Value) async throws -> Value {
        let waiterID = state.withLock { $0.makeID() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: Waiter) in
                let newFetchID: UInt64? = state.withLock { s in
                    if s.cancelledEarly.remove(waiterID) != nil {
                        continuation.resume(throwing: CancellationError())
                        return nil
                    }
                    if s.fetches[key] != nil {
                        s.fetches[key]!.waiters[waiterID] = continuation
                        return nil
                    }
                    let fetchID = s.makeID()
                    s.fetches[key] = Fetch(id: fetchID, waiters: [waiterID: continuation])
                    return fetchID
                }
                guard let fetchID = newFetchID else { return }
                let task = Task {
                    let result: Result<Value, any Error>
                    do { result = .success(try await fetch()) } catch { result = .failure(error) }
                    self.finish(key, fetchID: fetchID, with: result)
                }
                state.withLock { s in
                    if s.fetches[key]?.id == fetchID { s.fetches[key]!.task = task } else { task.cancel() }
                }
            }
        } onCancel: {
            detach(waiterID, from: key)
        }
    }

    /// Cancels every fetch; all waiters get a `CancellationError`.
    func cancelAll() {
        let fetches = state.withLock { s in
            defer { s.fetches.removeAll() }
            return Array(s.fetches.values)
        }
        for fetch in fetches {
            fetch.task?.cancel()
            for waiter in fetch.waiters.values { waiter.resume(throwing: CancellationError()) }
        }
    }

    private func detach(_ waiterID: UInt64, from key: Key) {
        let (waiter, orphanedTask): (Waiter?, Task<Void, Never>?) = state.withLock { s in
            guard let waiter = s.fetches[key]?.waiters.removeValue(forKey: waiterID) else {
                s.cancelledEarly.insert(waiterID)
                return (nil, nil)
            }
            guard s.fetches[key]!.waiters.isEmpty else { return (waiter, nil) }
            // Nobody waits anymore: forget it now, so a new caller starts a fresh fetch instead of
            // joining a cancelled one.
            return (waiter, s.fetches.removeValue(forKey: key)?.task)
        }
        orphanedTask?.cancel()
        waiter?.resume(throwing: CancellationError())
    }

    private func finish(_ key: Key, fetchID: UInt64, with result: Result<Value, any Error>) {
        let waiters = state.withLock { s -> [Waiter] in
            guard s.fetches[key]?.id == fetchID else { return [] }
            return Array(s.fetches.removeValue(forKey: key)!.waiters.values)
        }
        for waiter in waiters { waiter.resume(with: result) }
    }
}
