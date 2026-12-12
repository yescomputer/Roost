import Foundation
import RoostLinks

/// Fallback recognizer for plain text spans (URLs, mentions, hashtags, cashtags), supporting
/// full-width delimiters (`＠`, `＃`, `＄`) and stripping trailing sentence punctuation from URLs.
/// Overlap resolution in `TextRenderer` gives URLs higher priority than mentions and hashtags so
/// tokens inside URLs are never promoted to standalone entities.
enum TextRecognizer {
  private static let patterns: [(TextEntityKind, NSRegularExpression)] = {
    let sources: [(TextEntityKind, String)] = [
      (.url, #"https?://[^\s<>"\uFFFC]+"#),
      (.mention, #"(?<![\p{L}\p{N}_])[@＠]([A-Za-z0-9_]+)"#),
      (.hashtag, #"(?<![\p{L}\p{N}_])[#＃]([\p{L}\p{M}\p{N}_]+)"#),
      (.cashtag, #"(?<![\p{L}\p{N}_])[$＄]([A-Za-z][A-Za-z0-9_]{0,14})"#),
    ]
    return sources.compactMap { kind, pattern in
      let options: NSRegularExpression.Options = kind == .url ? [.caseInsensitive] : []
      return (try? NSRegularExpression(pattern: pattern, options: options)).map { (kind, $0) }
    }
  }()

  /// `coordinates` must be the map of `document.rawText` built for `document.indexUnit`.
  static func entities(in document: TextDocument, coordinates: inout TextCoordinateMap)
    -> [TextEntity]
  {
    var mayHaveURL = false
    var mayHaveMention = false
    var mayHaveHashtag = false
    var mayHaveCashtag = false
    var prev2: UInt8 = 0
    var prev1: UInt8 = 0
    for byte in document.rawText.utf8 {
      switch byte {
      case 0x2F:
        if prev2 == 0x3A && prev1 == 0x2F { mayHaveURL = true }
      case 0x40:
        mayHaveMention = true
      case 0x23:
        mayHaveHashtag = true
      case 0x24:
        mayHaveCashtag = true
      case 0xA0:
        if prev2 == 0xEF && prev1 == 0xBC { mayHaveMention = true }
      case 0x83:
        if prev2 == 0xEF && prev1 == 0xBC { mayHaveHashtag = true }
      case 0x84:
        if prev2 == 0xEF && prev1 == 0xBC { mayHaveCashtag = true }
      default:
        break
      }
      prev2 = prev1
      prev1 = byte
    }
    guard mayHaveURL || mayHaveMention || mayHaveHashtag || mayHaveCashtag else { return [] }

    let text = document.rawText as NSString
    let fullRange = NSRange(location: 0, length: text.length)
    var result: [TextEntity] = []
    for (kind, regex) in patterns {
      switch kind {
      case .url where !mayHaveURL: continue
      case .mention where !mayHaveMention: continue
      case .hashtag where !mayHaveHashtag: continue
      case .cashtag where !mayHaveCashtag: continue
      default: break
      }
      for match in regex.matches(in: document.rawText, range: fullRange) {
        var range = match.range
        var value: String
        if kind == .url {
          value = text.substring(with: range)
          while let last = value.last, ".,;!".contains(last) {
            value.removeLast()
            range.length -= String(last).utf16.count
          }
          guard SafeTextURL.parse(value) != nil else { continue }
        } else {
          value = text.substring(with: match.range(at: 1))
        }
        if kind == .mention && value.utf8.count > 15 { continue }
        let offsets: TextOffsets
        if document.indexUnit == .utf16 {
          offsets = TextOffsets(range.location, range.location + range.length)
        } else {
          guard let start = coordinates.scalarOffset(utf16: range.location),
            let end = coordinates.scalarOffset(utf16: range.location + range.length)
          else { continue }
          offsets = TextOffsets(start, end)
        }
        result.append(
          TextEntity(
            range: offsets, kind: kind, textRevision: document.textRevision,
            rawURL: kind == .url ? value : nil, value: kind == .url ? nil : value))
      }
    }
    return result
  }
}
