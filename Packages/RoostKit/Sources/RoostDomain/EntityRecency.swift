/// Actor-owned linked recency. Touching or retiring a row does not scan pinned entities.
package struct EntityRecency<Key: Hashable & Sendable>: Sendable {
  private struct Link: Sendable {
    var previous: Key?
    var next: Key?
  }
  private var links: [Key: Link] = [:]
  private var first: Key?
  private var last: Key?
  package init() {}
  var count: Int { links.count }
  var oldest: Key? { first }
  package mutating func remove(_ key: Key) {
    guard let link = links.removeValue(forKey: key) else { return }
    if let previous = link.previous { links[previous]?.next = link.next } else { first = link.next }
    if let next = link.next { links[next]?.previous = link.previous } else { last = link.previous }
  }
  package mutating func touch(_ key: Key) {
    remove(key)
    links[key] = Link(previous: last, next: nil)
    if let last { links[last]?.next = key } else { first = key }
    last = key
  }
  package mutating func popOldest() -> Key? {
    guard let first else { return nil }
    remove(first)
    return first
  }
}
