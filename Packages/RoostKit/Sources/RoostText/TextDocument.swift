public import Foundation
import RoostLinks

/// Explicit indexing basis declared by the producing protocol profile. Unicode scalar offsets,
/// UTF-16 code-unit offsets and grapheme clusters differ whenever astral scalars (such as emoji)
/// or combining sequences appear, so coordinate units are never inferred implicitly.
public enum TextIndexUnit: String, Sendable, Codable { case unicodeScalar, utf16 }
public struct TextOffsets: Sendable, Hashable, Codable {
  public let start: Int
  public let end: Int
  public init(_ start: Int, _ end: Int) {
    self.start = start
    self.end = end
  }
  public var length: Int { start >= 0 && end >= start ? end - start : 0 }
}

public enum TextEntityKind: String, Sendable, Codable {
  case url, mention, hashtag, cashtag, media, quote, bold, italic, strikethrough, code
  var isInteractive: Bool { [.url, .mention, .hashtag, .cashtag, .media, .quote].contains(self) }
  var priority: Int {
    switch self {
    case .media, .quote: 0
    case .url: 1
    case .mention: 2
    case .hashtag, .cashtag: 3
    default: 4
    }
  }
}

/// A structured annotation bound to a specific `textRevision`.
/// For link entities, `rawURL` (wire text), `display` (shortened presentation text) and
/// `expandedURL` (navigation target) remain separate and are never derived from one another.
public struct TextEntity: Sendable, Equatable, Codable {
  public let range: TextOffsets
  public let kind: TextEntityKind
  public let textRevision: String
  public let rawURL: String?
  public let expandedURL: String?
  public let display: String?
  public let value: String?
  public let targetID: String?
  public let associatedAttachment: Bool

  public init(
    range: TextOffsets, kind: TextEntityKind, textRevision: String, rawURL: String? = nil,
    expandedURL: String? = nil, display: String? = nil, value: String? = nil,
    targetID: String? = nil, associatedAttachment: Bool = false
  ) {
    self.range = range
    self.kind = kind
    self.textRevision = textRevision
    self.rawURL = rawURL
    self.expandedURL = expandedURL
    self.display = display
    self.value = value
    self.targetID = targetID
    self.associatedAttachment = associatedAttachment
  }
}

public struct TextEdit: Sendable, Equatable, Codable {
  public let range: TextOffsets
  public let replacement: String
  public let textRevision: String
  public init(range: TextOffsets, replacement: String, textRevision: String) {
    self.range = range
    self.replacement = replacement
    self.textRevision = textRevision
  }
}

/// Immutable text payload paired with its revision and indexing unit. Entities and display edits
/// whose `textRevision` does not match this document are rejected rather than applied against
/// mismatched offsets.
public struct TextDocument: Sendable, Equatable, Codable {
  public let rawText: String
  public let textRevision: String
  public let indexUnit: TextIndexUnit
  public let entities: [TextEntity]
  public let displayEdits: [TextEdit]
  /// Automatic reply recipients before the visible body. An empty prefix explicitly
  /// keeps a leading mention, while nil means the response supplied no usable boundary.
  public let replyPrefix: String?

  public init(
    rawText: String, textRevision: String, indexUnit: TextIndexUnit, entities: [TextEntity] = [],
    displayEdits: [TextEdit] = [], replyPrefix: String? = nil
  ) {
    self.rawText = rawText
    self.textRevision = textRevision
    self.indexUnit = indexUnit
    self.entities = entities
    self.displayEdits = displayEdits
    self.replyPrefix = replyPrefix
  }

  /// The document with the links that `isAttached` picks marked as standing for an attachment
  /// the post shows itself (its link card, Article or quoted post). Rendering hides such a link
  /// only where it ends the text; elsewhere it stays.
  public func associatingLinks(where isAttached: (TextEntity) -> Bool) -> TextDocument {
    var changed = false
    let marked = entities.map { entity -> TextEntity in
      guard entity.kind == .url, !entity.associatedAttachment, isAttached(entity) else {
        return entity
      }
      changed = true
      return TextEntity(
        range: entity.range, kind: entity.kind, textRevision: entity.textRevision,
        rawURL: entity.rawURL, expandedURL: entity.expandedURL, display: entity.display,
        value: entity.value, targetID: entity.targetID, associatedAttachment: true)
    }
    guard changed else { return self }
    return TextDocument(
      rawText: rawText, textRevision: textRevision, indexUnit: indexUnit, entities: marked,
      displayEdits: displayEdits, replyPrefix: replyPrefix)
  }

  /// Network response revisions may change without a semantic content change.
  public func hasSameContent(as other: TextDocument) -> Bool {
    guard rawText == other.rawText, indexUnit == other.indexUnit, replyPrefix == other.replyPrefix,
      entities.count == other.entities.count,
      displayEdits.count == other.displayEdits.count
    else { return false }
    return zip(entities, other.entities).allSatisfy { a, b in
      a.range == b.range && a.kind == b.kind && a.rawURL == b.rawURL
        && a.expandedURL == b.expandedURL
        && a.display == b.display && a.value == b.value && a.targetID == b.targetID
        && a.associatedAttachment == b.associatedAttachment
    }
      && zip(displayEdits, other.displayEdits).allSatisfy {
        $0.range == $1.range && $0.replacement == $1.replacement
      }
  }
}

public struct TextIssue: Sendable, Equatable, Codable {
  public enum Reason: String, Sendable, Codable {
    case invalidRange, staleRevision, invalidURL, overlap, budgetExceeded
  }
  public let entityIndex: Int?
  public let reason: Reason
  public init(_ reason: Reason, entityIndex: Int? = nil) {
    self.reason = reason
    self.entityIndex = entityIndex
  }
}

public enum TextTarget: Sendable, Equatable, Codable {
  case url(URL)
  case user(id: String?, name: String)
  case hashtag(String)
  case cashtag(String)
  public var url: URL? {
    switch self {
    case .url(let url): return url
    case .user(let id, let name):
      return LinkGrammar.encodeTextUser(id: id, name: name)
    case .hashtag(let tag):
      return LinkGrammar.encodeNative(.hashtag(tag))
    case .cashtag(let tag):
      return LinkGrammar.encodeNative(.cashtag(tag))
    }
  }
}

public struct TextRun: Sendable, Equatable, Codable {
  public let utf16Range: TextOffsets
  public let kind: TextEntityKind
  public let target: TextTarget?
  public init(utf16Range: TextOffsets, kind: TextEntityKind, target: TextTarget?) {
    self.utf16Range = utf16Range
    self.kind = kind
    self.target = target
  }
}

public struct RenderedText: Sendable, Equatable {
  public let text: String
  public let sourceRevision: String
  public let runs: [TextRun]
  public let issues: [TextIssue]

  public func attributedString() -> AttributedString {
    var output = AttributedString(text)
    for run in runs {
      guard
        let characterRange = Range(
          NSRange(location: run.utf16Range.start, length: run.utf16Range.length), in: text),
        let lower = AttributedString.Index(characterRange.lowerBound, within: output),
        let upper = AttributedString.Index(characterRange.upperBound, within: output)
      else { continue }
      let range = lower..<upper
      if let url = run.target?.url { output[range].link = url }
      let style: InlinePresentationIntent
      switch run.kind {
      case .bold: style = .stronglyEmphasized
      case .italic: style = .emphasized
      case .strikethrough: style = .strikethrough
      case .code: style = .code
      default: continue
      }
      let segments = output[range].runs.map { ($0.range, $0.inlinePresentationIntent ?? []) }
      for (segment, current) in segments {
        output[segment].inlinePresentationIntent = current.union(style)
      }
    }
    return output
  }
}
