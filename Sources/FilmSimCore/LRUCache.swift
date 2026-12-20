import Foundation

/// Small least-recently-used cache. `order` holds keys from least to most recently used; sized for N up to a few hundred.
public struct LRUCache<Key: Hashable, Value> {
    public private(set) var capacity: Int
    private var storage: [Key: Value] = [:]
    private var order: [Key] = []

    public init(capacity: Int) {
        self.capacity = max(0, capacity)
    }

    public var count: Int { storage.count }

    /// Returns the value for `key` and marks it most-recently used.
    public mutating func value(for key: Key) -> Value? {
        guard let v = storage[key] else { return nil }
        touch(key)
        return v
    }

    /// Returns the value for `key` without changing recency.
    public func peek(_ key: Key) -> Value? {
        storage[key]
    }

    /// Stores `value` (replacing any existing one) as most-recently used, evicting LRU entries beyond capacity.
    public mutating func insert(_ value: Value, for key: Key) {
        guard capacity > 0 else { return }
        if storage[key] != nil { touch(key) } else { order.append(key) }
        storage[key] = value
        evict()
    }

    @discardableResult
    public mutating func removeValue(for key: Key) -> Value? {
        guard let v = storage.removeValue(forKey: key) else { return nil }
        order.removeAll { $0 == key }
        return v
    }

    public mutating func removeAll(where shouldRemove: (Key) -> Bool) {
        order.removeAll { key in
            guard shouldRemove(key) else { return false }
            storage[key] = nil
            return true
        }
    }

    /// Changes capacity; shrinking evicts least-recently-used entries immediately.
    public mutating func setCapacity(_ capacity: Int) {
        self.capacity = max(0, capacity)
        evict()
    }

    private mutating func touch(_ key: Key) {
        if let i = order.firstIndex(of: key) { order.remove(at: i) }
        order.append(key)
    }

    private mutating func evict() {
        while order.count > capacity {
            storage[order.removeFirst()] = nil
        }
    }
}
