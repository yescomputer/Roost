import Foundation

/// How long X counts a post's text, following X's published counting rules (twitter-text,
/// configuration version 3): most Latin, Cyrillic and similar characters count once, other
/// characters (CJK among them) and each emoji count twice, and every link counts as 23
/// characters whatever its length. The limit for an account without a longer allowance is 280.
public enum PostLength {
  public static let limit = 280
  static let scale = 100
  static let defaultWeight = 200
  static let linkLength = 23
  /// Code point ranges that weigh 100 (one character); everything else weighs 200.
  static let lightRanges: [ClosedRange<UInt32>] = [
    0...4351, 8192...8205, 8208...8223, 8242...8247,
  ]

  /// The weighted length, in characters.
  public static func weighted(_ text: String) -> Int {
    let normalized = text.precomposedStringWithCanonicalMapping
    let links = linkRanges(in: normalized).sorted { $0.lowerBound < $1.lowerBound }
    var total = links.count * linkLength * scale
    var index = normalized.startIndex
    var linkCursor = 0
    while index < normalized.endIndex {
      while linkCursor < links.count, links[linkCursor].upperBound <= index {
        linkCursor += 1
      }
      if linkCursor < links.count, links[linkCursor].contains(index) {
        index = links[linkCursor].upperBound
        linkCursor += 1
        continue
      }
      let next = normalized.index(after: index)
      let cluster = normalized[index..<next]
      if isEmoji(cluster) {
        total += defaultWeight
      } else {
        for scalar in cluster.unicodeScalars {
          total += lightRanges.contains { $0.contains(scalar.value) } ? scale : defaultWeight
        }
      }
      index = next
    }
    return (total + scale - 1) / scale
  }

  /// Characters left before the limit; negative when the text is too long.
  public static func remaining(_ text: String, limit: Int = limit) -> Int {
    limit - weighted(text)
  }

  private static func isEmoji(_ cluster: Substring) -> Bool {
    guard let first = cluster.unicodeScalars.first else { return false }
    if first.properties.isEmojiPresentation { return true }
    // A text-default symbol shown as emoji (variation selector 16) or joined into a sequence.
    return first.properties.isEmoji
      && cluster.unicodeScalars.contains { $0.value == 0xFE0F || $0.value == 0x200D }
  }

  private static func linkRanges(in text: String) -> [Range<String.Index>] {
    let key = "RoostText.PostLength.linkDetector"
    let detector: NSDataDetector
    if let cached = Thread.current.threadDictionary[key] as? NSDataDetector {
      detector = cached
    } else if let created = try? NSDataDetector(
      types: NSTextCheckingResult.CheckingType.link.rawValue)
    {
      Thread.current.threadDictionary[key] = created
      detector = created
    } else {
      return []
    }
    return detector.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
      Range($0.range, in: text)
    }
  }
}
