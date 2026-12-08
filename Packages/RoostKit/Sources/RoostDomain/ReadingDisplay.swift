public enum ReadingDensity: String, Sendable, CaseIterable, Codable {
  case compact, comfortable, spacious
}

/// The distance between lines of post text, as a multiple of the text size.
public enum ReadingLineHeight: String, Sendable, CaseIterable, Codable {
  case compact, standard, relaxed
  /// Chinese, Japanese and Korean text sets denser than Latin and gets slightly more room.
  /// Long-form articles read with another tenth.
  public func multiple(cjk: Bool, article: Bool = false) -> Double {
    let base: Double =
      switch self {
      case .compact: cjk ? 1.35 : 1.30
      case .standard: cjk ? 1.45 : 1.40
      case .relaxed: cjk ? 1.60 : 1.55
      }
    return base + (article ? 0.1 : 0)
  }
  /// The system font's own line height is about 1.19 times its size, also with CJK fallback.
  public static let naturalMultiple = 1.19
  /// The extra space SwiftUI or TextKit adds between lines for this text, never negative.
  public func spacing(size: Double, text: some StringProtocol, article: Bool = false) -> Double {
    spacing(size: size, cjk: Self.isCJKDominant(text), article: article)
  }
  /// `spacing(size:text:article:)` for a text whose script was already read.
  public func spacing(size: Double, cjk: Bool, article: Bool = false) -> Double {
    let extra = (multiple(cjk: cjk, article: article) - Self.naturalMultiple)
    return max(0, (extra * size * 2).rounded() / 2)
  }
  /// At least three in ten of the first letters are Han, kana or Hangul.
  public static func isCJKDominant(_ text: some StringProtocol) -> Bool {
    var letters = 0
    var cjk = 0
    for scalar in text.unicodeScalars.prefix(400) where scalar.properties.isAlphabetic {
      letters += 1
      switch scalar.value {
      case 0x3040...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xAC00...0xD7AF, 0xF900...0xFAFF,
        0x20000...0x2FA1F:
        cjk += 1
      default: break
      }
    }
    return letters > 0 && cjk * 10 >= letters * 3
  }
}

public enum PostLineLimit {
  public static let range = 3...30
  public static let defaultValue = 10
  public static func accepts(_ value: String) -> Bool {
    guard let lines = Int(value), String(lines) == value else { return false }
    return range.contains(lines)
  }
}
