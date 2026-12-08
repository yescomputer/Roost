import Foundation

/// Local attention only; it never changes X's server unread state.
public struct NotificationViews: Sendable, Equatable {
  public let ids: [String]
  public let storedValue: String
  public init?(_ ids: [String]) {
    guard ids.count <= 4096, Set(ids).count == ids.count,
      ids.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 1024 }),
      let data = try? JSONEncoder().encode(ids), data.count <= 8_388_608,
      let value = String(data: data, encoding: .utf8)
    else { return nil }
    self.ids = ids
    storedValue = value
  }
  public init?(storedValue: String) {
    guard storedValue.utf8.count <= 8_388_608,
      let ids = try? JSONDecoder().decode([String].self, from: Data(storedValue.utf8))
    else { return nil }
    self.init(ids)
  }
  public func viewing(_ entries: [String]) -> Self {
    var existing = Set(ids)
    let new = entries.filter { existing.insert($0).inserted }
    return Self(Array((ids + new).suffix(4096))) ?? self
  }
}
