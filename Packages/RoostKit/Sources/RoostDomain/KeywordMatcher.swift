import Foundation

/// Immutable literal substring search for a validated KeywordFilterList. Both sides use NFC
/// followed by one single-scalar fold, exactly as FilterPattern's case-insensitive literals.
/// Folding's idempotence is checked over every Unicode scalar in KeywordMatcherTests.
public struct KeywordMatcher: Sendable {
  /// Each first scalar indexes the remaining scalars, including an empty tail for one letter.
  private let buckets: [UInt32: [[UInt32]]]
  public static let empty = KeywordMatcher(keywords: [])
  public var isEmpty: Bool { buckets.isEmpty }

  init(keywords: [String]) {
    var buckets: [UInt32: [[UInt32]]] = [:]
    for keyword in keywords {
      let scalars = keyword.unicodeScalars.map { FilterCaseFolding.fold($0).value }
      guard let first = scalars.first else { continue }
      buckets[first, default: []].append(Array(scalars.dropFirst()))
    }
    self.buckets = buckets
  }

  /// Normalize and fold the text once; return on the first hit without collecting matches.
  public func matches(_ text: String) -> Bool {
    guard !isEmpty else { return false }
    let scalars = text.precomposedStringWithCanonicalMapping.unicodeScalars.map {
      FilterCaseFolding.fold($0).value
    }
    for index in scalars.indices {
      guard let tails = buckets[scalars[index]] else { continue }
      for tail in tails where tail.count <= scalars.count - index - 1 {
        var offset = 0
        while offset < tail.count, tail[offset] == scalars[index + 1 + offset] { offset += 1 }
        if offset == tail.count { return true }
      }
    }
    return false
  }
}
