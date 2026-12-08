public import Foundation
public import RoostIdentity
public import RoostText

/// A translation kept apart from the original, for the text revision it was made from. Posts are
/// translated only by X's built-in translation (D9, confirmed 2026-09-25 and narrowed to X alone
/// on 2026-09-27).
public struct Translation: Sendable, Equatable {
  public let sourceRevision: String
  public let text: String
  public let detectedSource: String?
  public let provider: String
  public let entities: [TextEntity]
  public init(
    sourceRevision: String, text: String, detectedSource: String?, provider: String,
    entities: [TextEntity] = []
  ) {
    self.sourceRevision = sourceRevision
    self.text = text
    self.detectedSource = detectedSource
    self.provider = provider
    self.entities = entities
  }
  /// Recalculate ranges in the translated text. Original offsets never apply to a translation.
  public func rendered(original: TextDocument?) -> AttributedString {
    let revision = renderingRevision
    let known = Set(entities.compactMap(\.rawURL))
    let fallback = (original?.entities ?? []).filter {
      $0.kind == .url && $0.rawURL.map { !known.contains($0) } == true
    }.flatMap {
      Self.urlEntities(
        in: text, raw: $0.rawURL, expanded: $0.expandedURL, display: $0.display,
        revision: revision)
    }
    return TextRenderer.render(
      TextDocument(
        rawText: text, textRevision: revision, indexUnit: .utf16,
        entities: entities + fallback)
    ).attributedString()
  }
  /// The revision the translated text is rendered under. The entities were made together with
  /// this text, so their shared revision is used as is; the text is hashed only when they
  /// disagree, so a stray entity is still dropped as stale.
  private var renderingRevision: String {
    guard let first = entities.first?.textRevision else { return "translation" }
    return entities.allSatisfy({ $0.textRevision == first }) ? first : Self.revision(of: text)
  }

  /// Every standalone occurrence of `raw`: not preceded or followed by a character that could
  /// continue a URL.
  static func urlEntities(
    in text: String, raw: String?, expanded: String?, display: String?,
    revision: String
  ) -> [TextEntity] {
    guard let raw, !raw.isEmpty else { return [] }
    let source = text as NSString
    let length = source.length
    var result: [TextEntity] = []
    var location = 0
    while location < length {
      let found = source.range(
        of: raw, options: [.literal],
        range: NSRange(location: location, length: length - location))
      guard found.location != NSNotFound, found.length > 0 else { break }
      let end = NSMaxRange(found)
      let before = found.location > 0 ? source.character(at: found.location - 1) : nil
      let after = end < length ? source.character(at: end) : nil
      if before.map(continuesURL) != true, after.map(continuesURL) != true {
        result.append(
          TextEntity(
            range: TextOffsets(found.location, end), kind: .url, textRevision: revision,
            rawURL: raw, expandedURL: expanded, display: display))
        location = end
      } else {
        location = found.location + 1
      }
    }
    return result
  }

  private static func continuesURL(_ unit: UInt16) -> Bool {
    switch unit {
    case 0x30...0x39, 0x41...0x5A, 0x61...0x7A: true
    default: "_/?#%=&+-".utf16.contains(unit)
    }
  }
  /// Shown only while the original still has the same text revision.
  public func applies(to revision: String) -> Bool { sourceRevision == revision }

  /// A stable revision for the exact text a translation was made from.
  public static func revision(of text: String) -> String {
    Data(text.utf8).sha256Hex
  }

  public static let xProvider = "x"
}

/// A post to translate with X's built-in translation (X-REST-32). X translates by post ID, so
/// the displayed text only supplies the revision the result is bound to.
public struct PostTranslationRequest: Sendable, Equatable {
  public let owner: AccountRef
  public let post: PostIdentity
  public let textRevision: String
  public let target: String
  public init(owner: AccountRef, post: PostIdentity, textRevision: String, target: String) {
    self.owner = owner
    self.post = post
    self.textRevision = textRevision
    self.target = target
  }
}

public enum PostTranslationError: Error, Sendable, Equatable {
  /// The provider has no reviewed request description yet; nothing was sent.
  case unavailable
  case failed
}

public protocol PostTranslating: Sendable {
  func translate(_ request: PostTranslationRequest) async throws(PostTranslationError)
    -> Translation
}

/// X's built-in translation (X-REST-32), as the web client was observed sending it on 2026-09-28:
/// a POST whose body is JSON text sent as `text/plain`, naming the content type, the post ID and
/// the lowercase target language. X answers with one JSON object per line: pieces of the
/// translated text in order, then its entities.
public enum XPostTranslation {
  public static let contractID = "X-REST-32"
  public static let path = "/2/grok/translation.json"
  public static let contentType = "text/plain;charset=UTF-8"

  public static func body(postID: String, target: String) throws -> Data {
    let object: [String: String] = [
      "content_type": "POST", "id": postID, "dst_lang": target.lowercased(),
    ]
    return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
  }

  /// The lowercase language code of a language identifier, for example "zh" for "zh-Hans-CN".
  public static func target(for identifier: String) -> String {
    let code = Locale.Language(identifier: identifier).languageCode?.identifier ?? identifier
    return code.lowercased()
  }

  /// The translated text: every line's `result.text`, joined in order. X sends the entities
  /// after the text, and has been seen to end a complete answer with an `error` line (code 60,
  /// "write() while write is pending"); an error after the entities ends the answer. Nil when an
  /// error comes before them, when a line is neither, or when no line carries text, so a cut-off
  /// or unexpected answer is never shown as a translation.
  public static func decode(_ data: Data) -> TextDocument? {
    guard let body = String(data: data, encoding: .utf8) else { return nil }
    var text = ""
    var entities = false
    var urls: [[String: Any]] = []
    for line in body.split(whereSeparator: \.isNewline) {
      let trimmed = line.trimmingCharacters(in: .whitespaces)
      guard !trimmed.isEmpty else { continue }
      guard
        let object = try? JSONSerialization.jsonObject(with: Data(trimmed.utf8)) as? [String: Any]
      else { return nil }
      if let result = object["result"] as? [String: Any] {
        if let piece = result["text"] as? String { text += piece }
        if result["entities"] != nil {
          entities = true
          urls += (result["entities"] as? [String: Any])?["urls"] as? [[String: Any]] ?? []
        }
      } else if object["error"] != nil {
        guard entities else { return nil }
        break
      } else {
        return nil
      }
    }
    guard !text.isEmpty else { return nil }
    let revision = Translation.revision(of: text)
    return TextDocument(
      rawText: text, textRevision: revision, indexUnit: .utf16,
      entities: urls.flatMap {
        Translation.urlEntities(
          in: text, raw: $0["url"] as? String,
          expanded: $0["expanded_url"] as? String, display: $0["display_url"] as? String,
          revision: revision)
      })
  }
}
