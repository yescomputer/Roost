import Foundation

public struct MentionQuery: Sendable, Equatable {
  public let sourceText: String
  public let selection: TextOffsets
  public let range: TextOffsets
  public let prefix: String
}
public struct HashtagQuery: Sendable, Equatable {
  public let sourceText: String
  public let selection: TextOffsets
  public let range: TextOffsets
  /// The topic as typed, including the leading `#` (what X's own composer searches for).
  public let prefix: String
}
public struct ComposerTextEdit: Sendable, Equatable {
  public let text: String
  public let selection: TextOffsets
}

/// Editing coordinates are always UTF-16, as required by UITextView. These helpers never
/// modify text during marked-text input and reject stale suggestion selections.
public enum ComposerText {
  private static let mentionAtCaret = try? NSRegularExpression(
    pattern: #"(?<![\p{L}\p{N}_])[@＠]([A-Za-z0-9_]{0,15})$"#)

  public static func mentionQuery(
    in text: String, selection: TextOffsets, isComposing: Bool = false
  ) -> MentionQuery? {
    guard !isComposing, selection.start == selection.end,
      TextCoordinates.utf16(selection, in: text, unit: .utf16) != nil
    else { return nil }
    let raw = text as NSString
    // Only the 16 code units before the caret can hold the token; transparent bounds let the
    // lookbehind still see the text before them.
    var lower = max(0, selection.start - 16)
    if lower > 0, UTF16.isTrailSurrogate(raw.character(at: lower)) { lower -= 1 }
    guard
      let expression = mentionAtCaret,
      let match = expression.firstMatch(
        in: text, options: [.withTransparentBounds],
        range: NSRange(location: lower, length: selection.start - lower)),
      NSMaxRange(match.range) == selection.start,
      !urlCovers(start: match.range.location, end: selection.start, in: raw)
    else { return nil }
    var end = selection.start
    while end < raw.length, isHandle(raw.character(at: end)) { end += 1 }
    guard end - match.range.location - 1 <= 15 else { return nil }
    return MentionQuery(
      sourceText: text, selection: selection,
      range: TextOffsets(match.range.location, end),
      prefix: raw.substring(with: match.range(at: 1)))
  }

  /// The hashtag being typed at the caret. A bare `#` is a query of its own so the editor
  /// can decide when to ask the server; only 1...60 characters after it are accepted. The
  /// token is scanned by Character, never by UTF-16 code unit, so a letter outside the BMP is
  /// part of the topic instead of splitting it.
  public static func hashtagQuery(
    in text: String, selection: TextOffsets, isComposing: Bool = false
  ) -> HashtagQuery? {
    guard !isComposing, selection.start == selection.end,
      TextCoordinates.utf16(selection, in: text, unit: .utf16) != nil,
      let caret = String.Index(
        text.utf16.index(text.utf16.startIndex, offsetBy: selection.start), within: text)
    else { return nil }
    // Scan back over whole Characters so a letter outside the BMP stays in the topic.
    var start = caret
    var count = 0
    while start > text.startIndex {
      let previous = text.index(before: start)
      guard isHashtag(text[previous..<start]) else { break }
      start = previous
      count += 1
      guard count <= 60 else { return nil }
    }
    guard start > text.startIndex else { return nil }
    let hash = text.index(before: start)
    guard text[hash] == "#" else { return nil }
    if hash > text.startIndex {
      let earlier = text.index(before: hash)
      guard !isHashtag(text[earlier..<hash]) else { return nil }
    }
    var end = caret
    while end < text.endIndex {
      let next = text.index(after: end)
      guard isHashtag(text[end..<next]) else { break }
      end = next
      count += 1
      guard count <= 60 else { return nil }
    }
    let startOffset = text.utf16.distance(from: text.startIndex, to: hash)
    let endOffset = text.utf16.distance(from: text.startIndex, to: end)
    guard !urlCovers(start: startOffset, end: selection.start, in: text as NSString) else {
      return nil
    }
    return HashtagQuery(
      sourceText: text, selection: selection,
      range: TextOffsets(startOffset, endOffset),
      prefix: String(text[hash..<end]))
  }

  /// Replaces only the hashtag token under the caret, keeping every other `#` in the text.
  public static func completing(
    _ query: HashtagQuery, topic: String, in text: String, selection: TextOffsets
  ) -> ComposerTextEdit? {
    guard text == query.sourceText, selection == query.selection,
      topic.first == "#", (2...61).contains(topic.utf16.count),
      topic.unicodeScalars.dropFirst().allSatisfy({
        CharacterSet.alphanumerics.contains($0) || $0 == "_"
      })
    else { return nil }
    let raw = text as NSString
    let inserted = topic + (query.range.end == raw.length ? " " : "")
    let output = raw.replacingCharacters(
      in: NSRange(location: query.range.start, length: query.range.length), with: inserted)
    let cursor = query.range.start + inserted.utf16.count
    return ComposerTextEdit(text: output, selection: TextOffsets(cursor, cursor))
  }

  /// One Character is a topic character when every scalar in it is a letter, a digit or `_`;
  /// a composed or astral Character is never split.
  private static func isHashtag(_ character: Substring) -> Bool {
    guard !character.isEmpty else { return false }
    return character.unicodeScalars.allSatisfy {
      CharacterSet.alphanumerics.contains($0) || $0 == "_"
    }
  }

  public static func completing(
    _ query: MentionQuery, username: String, in text: String, selection: TextOffsets
  ) -> ComposerTextEdit? {
    guard text == query.sourceText, selection == query.selection,
      (1...15).contains(username.utf8.count), username.utf16.allSatisfy(isHandle)
    else { return nil }
    let raw = text as NSString
    let inserted = "@" + username + (query.range.end == raw.length ? " " : "")
    let output = raw.replacingCharacters(
      in: NSRange(location: query.range.start, length: query.range.length), with: inserted)
    let cursor = query.range.start + inserted.utf16.count
    return ComposerTextEdit(text: output, selection: TextOffsets(cursor, cursor))
  }

  /// Whether a recognized URL covers `start...end`. No recognized entity spans one of the
  /// white-space units below, so rendering only the run of text between them around the token
  /// yields the same URL runs as rendering the whole document, without restyling all of it on
  /// every keystroke.
  private static func urlCovers(start: Int, end: Int, in raw: NSString) -> Bool {
    var lower = start
    while lower > 0, !isSeparator(raw.character(at: lower - 1)) { lower -= 1 }
    var upper = end
    while upper < raw.length, !isSeparator(raw.character(at: upper)) { upper += 1 }
    let segment = raw.substring(with: NSRange(location: lower, length: upper - lower))
    guard segment.contains("://") else { return false }
    let document = TextDocument(rawText: segment, textRevision: "editor", indexUnit: .utf16)
    return TextRenderer.render(document).runs.contains {
      $0.kind == .url && $0.utf16Range.start + lower <= start && $0.utf16Range.end + lower >= end
    }
  }

  /// A subset of ICU's `\s`, which ends every recognized entity: tab, line feed, form feed,
  /// carriage return, space, no-break space, line and paragraph separators, ideographic space.
  private static func isSeparator(_ unit: UInt16) -> Bool {
    switch unit {
    case 0x09, 0x0A, 0x0C, 0x0D, 0x20, 0xA0, 0x2028, 0x2029, 0x3000: true
    default: false
    }
  }

  private static func isHandle(_ value: UInt16) -> Bool {
    (65...90).contains(value) || (97...122).contains(value) || (48...57).contains(value)
      || value == 95
  }
}
