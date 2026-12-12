import Foundation

/// How long X counts a post's text, following X's published counting rules (twitter-text,
/// configuration version 3): most Latin, Cyrillic and similar characters count once, other
/// characters (CJK among them) and each emoji count twice, and every link counts as 23
/// characters whatever its length. The limit for an account without a longer allowance is 280.
public enum PostLength {
  public static let limit = 280
  private static let linkLength = 23

  /// The weighted length, in characters.
  public static func weighted(_ text: String) -> Int {
    if text.isEmpty { return 0 }
    if let fastWeight = plainTextWeight(of: text) { return fastWeight }
    // Every non-ASCII scalar has more UTF-8 bytes than UTF-16 units. ASCII is
    // already NFC, and each byte outside a detected link weighs exactly one.
    let ascii = text.utf8.count == text.utf16.count
    var normalized = ascii ? text : text.precomposedStringWithCanonicalMapping
    normalized.makeContiguousUTF8()
    let matches = linkMatches(in: normalized, utf16Length: normalized.utf16.count)
    if ascii && matches.isEmpty { return normalized.utf8.count }

    var start = normalized.startIndex
    var total = 0
    // NSDataDetector returns nonoverlapping matches in source order. Keep
    // Foundation's boundary checks for links next to combining characters.
    for match in matches {
      guard let range = Range(match.range, in: normalized) else { continue }
      total += linkLength
      if range.lowerBound > start {
        total += weight(in: normalized, from: start, to: range.lowerBound, ascii: ascii)
      }
      start = max(start, range.upperBound)
    }
    return total + weight(in: normalized, from: start, to: normalized.endIndex, ascii: ascii)
  }

  /// Characters left before the limit; negative when the text is too long.
  public static func remaining(_ text: String, limit: Int = limit) -> Int {
    limit - weighted(text)
  }

  /// These ASCII characters, Han, kana and precomposed Hangul contain no link
  /// delimiters and remain unchanged under NFC. CRLF is the only possible
  /// multi-scalar cluster and weighs two. Other text goes through Foundation.
  static func plainTextWeight(of text: String) -> Int? {
    var total = 0
    for scalar in text.unicodeScalars {
      let value = scalar.value
      if value < 0x80 {
        if (value >= 0x61 && value <= 0x7A)
          || value == 0x20
          || (value >= 0x41 && value <= 0x5A)
          || (value >= 0x30 && value <= 0x39)
          || value == 0x2D
          || value == 0x0A || value == 0x0D || value == 0x09
        {
          total += 1
        } else {
          return nil
        }
      } else if (value >= 0x4E00 && value <= 0x9FFF)
        || (value >= 0xAC00 && value <= 0xD7A3)
        || (value >= 0x3041 && value <= 0x3096)
        || (value >= 0x30A1 && value <= 0x30FA)
        || value == 0x30FC
      {
        total += 2
      } else {
        return nil
      }
    }
    return total
  }

  private static func weight(
    in text: String, from start: String.Index, to end: String.Index, ascii: Bool
  ) -> Int {
    if ascii { return text.utf8.distance(from: start, to: end) }
    let scalars = text.unicodeScalars
    var index = start
    var total = 0
    while index < end {
      let next = text.index(after: index)
      let first = scalars[index]
      let second = scalars.index(after: index)
      if second == next {
        total += scalarWeight(first.value)
      } else {
        total += clusterWeight(first: first, rest: scalars[second..<next])
      }
      index = next
    }
    return total
  }

  /// Only a multi-scalar cluster can weigh differently from its first
  /// scalar plus the rest. Emoji presentation always costs two.
  private static func clusterWeight(
    first: Unicode.Scalar, rest: String.UnicodeScalarView.SubSequence
  ) -> Int {
    if first.properties.isEmojiPresentation { return 2 }
    let canBeEmoji = first.properties.isEmoji
    var total = scalarWeight(first.value)
    for scalar in rest {
      if canBeEmoji, scalar.value == 0xFE0F || scalar.value == 0x200D { return 2 }
      total += scalarWeight(scalar.value)
    }
    return total
  }

  private static func scalarWeight(_ value: UInt32) -> Int {
    switch value {
    case 0...4351, 8192...8205, 8208...8223, 8242...8247: 1
    default: 2
    }
  }

  private static func linkMatches(in text: String, utf16Length: Int) -> [NSTextCheckingResult] {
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
    return detector.matches(in: text, range: NSRange(location: 0, length: utf16Length))
  }
}
