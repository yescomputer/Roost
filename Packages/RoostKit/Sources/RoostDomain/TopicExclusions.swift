import Foundation

/// Permanent, local choices for one account's For You feed. Values remain opaque and are
/// checked against the live directory by the reader before each filtered request.
public struct TopicExclusions: Sendable, Equatable {
  public let ids: [String]
  public let storedValue: String

  public init?(_ ids: [String]) {
    guard ids.count <= 128, ids.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 1024 }) else {
      return nil
    }
    let canonical = Set(ids).sorted()
    guard let data = try? JSONEncoder().encode(canonical),
      let value = String(data: data, encoding: .utf8)
    else { return nil }
    self.ids = canonical
    storedValue = value
  }

  public init?(storedValue: String) {
    // Bound decoding even if a corrupted row contains a huge JSON collection. JSON escaping
    // can use six bytes for a single byte in an otherwise valid opaque value.
    guard storedValue.utf8.count <= 1_048_576,
      let ids = try? JSONDecoder().decode([String].self, from: Data(storedValue.utf8))
    else { return nil }
    self.init(ids)
  }
}
