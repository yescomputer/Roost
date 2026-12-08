/// Small actor-owned memory cache. Capacity is entries, recency advances on successful reads.
/// Reads, inserts, removals and evictions take constant time.
public struct LRUCache<Key: Hashable & Sendable, Value: Sendable>: Sendable {
  public let capacity: Int
  public let maximumCost: Int
  public private(set) var cost = 0
  private var values: [Key: Value] = [:]
  private var costs: [Key: Int] = [:]
  private var recency = EntityRecency<Key>()
  public init(capacity: Int, maximumCost: Int = Int.max) {
    self.capacity = max(0, capacity)
    self.maximumCost = max(0, maximumCost)
  }
  public var count: Int { values.count }
  public mutating func value(for key: Key) -> Value? {
    guard let value = values[key] else { return nil }
    recency.touch(key)
    return value
  }
  public mutating func insert(_ value: Value, for key: Key, cost: Int = 1) {
    remove(key)
    guard capacity > 0, cost >= 0, cost <= maximumCost else { return }
    while let oldest = recency.oldest,
      values.count >= capacity || cost > maximumCost - self.cost
    {
      remove(oldest)
    }
    values[key] = value
    costs[key] = cost
    self.cost += cost
    recency.touch(key)
  }
  public mutating func remove(_ key: Key) {
    values.removeValue(forKey: key)
    cost -= costs.removeValue(forKey: key) ?? 0
    recency.remove(key)
  }
  public mutating func removeAll(where shouldRemove: (Key) -> Bool) {
    let victims = values.keys.filter(shouldRemove)
    for key in victims { remove(key) }
  }
  public mutating func removeAll() {
    values.removeAll()
    costs.removeAll()
    cost = 0
    recency = EntityRecency()
  }
}
