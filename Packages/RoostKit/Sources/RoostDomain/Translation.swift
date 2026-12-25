public import Foundation
public import RoostIdentity
public import RoostText

/// A translation kept apart from the original, for the text revision it was made from.
public struct Translation: Sendable, Equatable, Codable {
  public let sourceRevision: String
  public let text: String
  public let detectedSource: String?
  public let provider: String
  /// Human-readable name of the provider that produced this translation (nil for built-in X).
  public let providerDisplayName: String?
  public let entities: [TextEntity]
  /// An advisory only. A localized number or unit conversion can be legitimate.
  public var needsNumberReview: Bool?

  public init(
    sourceRevision: String,
    text: String,
    detectedSource: String?,
    provider: String,
    providerDisplayName: String? = nil,
    entities: [TextEntity] = []
  ) {
    self.sourceRevision = sourceRevision
    self.text = text
    self.detectedSource = detectedSource
    self.provider = provider
    self.providerDisplayName = providerDisplayName
    self.entities = entities
  }

  /// Recalculate ranges in the translated text. Original offsets never apply to a translation.
  ///
  /// Built-in X translations use X's server-supplied entities plus original URL fallbacks.
  /// Cloud translations treat model/provider output as untrusted data and link only URLs,
  /// mentions, hashtags, and cashtags verified against the original post's entities.
  public func rendered(original: TextDocument?) -> AttributedString {
    let revision = renderingRevision
    if provider != Self.xProvider {
      let verified = Self.verifiedCloudEntities(in: text, original: original, revision: revision)
      return TextRenderer.render(
        TextDocument(
          rawText: text, textRevision: revision, indexUnit: .utf16, entities: verified),
        recognizeEntities: false
      ).attributedString()
    }
    let known = Set(entities.compactMap(\.rawURL))
    let fallback = (original?.entities ?? []).filter {
      [.url, .media, .quote].contains($0.kind) && $0.rawURL.map { !known.contains($0) } == true
    }.flatMap {
      Self.urlEntities(
        in: text, raw: $0.rawURL, expanded: $0.expandedURL, display: $0.display,
        revision: revision, associatedAttachment: $0.associatedAttachment)
    }
    let tags = Self.originalHashtags(original)
    return TextRenderer.render(
      TextDocument(
        rawText: text, textRevision: revision, indexUnit: .utf16,
        entities: entities + fallback
          + Self.hashtagEntities(in: text, known: tags, revision: revision))
    ).attributedString()
  }

  /// The hashtags the original links, by lowercased name.
  private static func originalHashtags(_ original: TextDocument?) -> [String: String] {
    guard let original else { return [:] }
    var tags: [String: String] = [:]
    for entity in original.entities where entity.kind == .hashtag {
      if let value = entity.value, !value.isEmpty { tags[value.lowercased()] = value }
    }
    guard original.rawText.contains(where: { $0 == "#" || $0 == "＃" }) else { return tags }
    for run in TextRenderer.render(original).runs {
      if case .hashtag(let tag) = run.target, !tag.isEmpty {
        tags[tag.lowercased()] = tags[tag.lowercased()] ?? tag
      }
    }
    return tags
  }

  /// Every "#tag" of the original kept in the translation. A Chinese or Japanese translation
  /// often sets no space around it ("这款产品#Robot借助…"), where the general recognizer finds no
  /// tag or takes the words after it for part of one; the original says where the tag ends.
  static func hashtagEntities(
    in text: String, known tags: [String: String], revision: String
  ) -> [TextEntity] {
    guard !tags.isEmpty else { return [] }
    let names = tags.keys.sorted { $0.utf16.count > $1.utf16.count }
      .map(NSRegularExpression.escapedPattern).joined(separator: "|")
    // A Latin tag ends before the next Han or kana character; no tag ends inside a word of its
    // own script, so "#AI" is not found in "#AIR".
    guard
      let regex = try? NSRegularExpression(
        pattern: "(?<![A-Za-z0-9_&/])[#＃](\(names))(?![A-Za-z0-9_\\p{M}])",
        options: .caseInsensitive)
    else { return [] }
    let source = text as NSString
    return regex.matches(in: text, range: NSRange(location: 0, length: source.length))
      .compactMap { match in
        let token = source.substring(with: match.range(at: 1))
        guard let tag = tags[token.lowercased()] else { return nil }
        return TextEntity(
          range: TextOffsets(match.range.location, NSMaxRange(match.range)), kind: .hashtag,
          textRevision: revision, value: tag)
      }
  }

  /// The translation as plain text for a place that keeps only the original's shown text, such
  /// as the reading history: X's `t.co` addresses, which nobody can read, become the addresses
  /// the original shows, in order, and those beyond them (a photo's or a quote's own link, which
  /// the original does not show) go.
  package func preview(shownOriginal: String) -> String {
    let rendered = String(self.rendered(original: nil).characters)
    guard let short = Self.shortLinkRegex, let address = Self.shownAddressRegex else {
      return rendered
    }
    let source = rendered as NSString
    let links = short.matches(in: rendered, range: NSRange(location: 0, length: source.length))
    guard !links.isEmpty else { return rendered }
    let shown = shownOriginal as NSString
    var addresses = address.matches(
      in: shownOriginal, range: NSRange(location: 0, length: shown.length)
    ).map { shown.substring(with: $0.range) }[...]
    var output = ""
    var end = 0
    for match in links {
      output += source.substring(
        with: NSRange(location: end, length: match.range.location - end))
      output += addresses.popFirst() ?? ""
      end = NSMaxRange(match.range)
    }
    output += source.substring(from: end)
    return output.trimmingCharacters(in: .whitespacesAndNewlines)
  }
  private static let shortLinkRegex = try? NSRegularExpression(
    pattern: #"https?://t\.co/[A-Za-z0-9]+"#, options: .caseInsensitive)
  /// An address as a post shows it: with or without its scheme ("papero.dev/a…").
  private static let shownAddressRegex = try? NSRegularExpression(
    pattern:
      #"(?<![\w@./])(?:https?://)?(?:[A-Za-z0-9-]+\.)+[A-Za-z]{2,}(?:/[\x21-\x7E…]*)?(?![\w@])"#)

  /// The revision the translated text is rendered under. The entities were made together with
  /// this text, so their shared revision is used as is; the text is hashed only when they
  /// disagree, so a stray entity is still dropped as stale.
  private var renderingRevision: String {
    guard let first = entities.first?.textRevision else { return "translation" }
    return entities.allSatisfy({ $0.textRevision == first }) ? first : Self.revision(of: text)
  }

  /// Extracts interactive entities from `translatedText` ONLY when they match a verified URL,
  /// mention, hashtag, or cashtag present in `original`. Newly invented URLs or mentions are kept
  /// as plain non-clickable text.
  private static func verifiedCloudEntities(
    in translatedText: String, original: TextDocument?, revision: String
  ) -> [TextEntity] {
    guard let original else { return [] }
    let originalRendered = TextRenderer.render(original, recognizeEntities: true)
    var result: [TextEntity] = []

    // 1. Verified URL mappings from original entities and rendered URL runs.
    struct URLCandidate {
      let raw: String
      let expanded: String
      let display: String?
    }
    var seenURLKeys: Set<String> = []
    var urlCandidates: [URLCandidate] = []
    func addURLCandidate(raw: String?, expanded: String?, display: String?) {
      guard let raw, !raw.isEmpty else { return }
      let resolved = expanded ?? raw
      guard !resolved.isEmpty, seenURLKeys.insert(raw).inserted else { return }
      urlCandidates.append(URLCandidate(raw: raw, expanded: resolved, display: display))
    }
    for entity in original.entities where entity.kind == .url {
      addURLCandidate(raw: entity.rawURL, expanded: entity.expandedURL, display: entity.display)
      addURLCandidate(
        raw: entity.expandedURL, expanded: entity.expandedURL ?? entity.rawURL,
        display: entity.display)
      if let display = entity.display, !display.isEmpty,
        display.contains(".") || display.contains("/")
      {
        addURLCandidate(
          raw: display, expanded: entity.expandedURL ?? entity.rawURL, display: display)
      }
    }
    let originalNSString = originalRendered.text as NSString
    for run in originalRendered.runs {
      guard case .url(let url) = run.target else { continue }
      addURLCandidate(raw: url.absoluteString, expanded: url.absoluteString, display: nil)
      let nsRange = NSRange(location: run.utf16Range.start, length: run.utf16Range.length)
      if NSMaxRange(nsRange) <= originalNSString.length {
        let token = originalNSString.substring(with: nsRange)
        addURLCandidate(raw: token, expanded: url.absoluteString, display: nil)
      }
    }
    // Longer URLs first so an expanded URL wins over a prefix substring if both exist.
    urlCandidates.sort { $0.raw.utf16.count > $1.raw.utf16.count }
    for candidate in urlCandidates {
      result += urlEntities(
        in: translatedText, raw: candidate.raw, expanded: candidate.expanded,
        display: candidate.display, revision: revision)
    }

    // 2. Verified mentions, hashtags, and cashtags from original.
    var verifiedMentions: [String: (name: String, targetID: String?)] = [:]
    var verifiedHashtags: [String: String] = [:]
    var verifiedCashtags: [String: String] = [:]

    for entity in original.entities {
      switch entity.kind {
      case .mention:
        if let value = entity.value, !value.isEmpty {
          verifiedMentions[value.lowercased()] = (value, entity.targetID)
        }
      case .hashtag:
        if let value = entity.value, !value.isEmpty {
          verifiedHashtags[value.lowercased()] = value
        }
      case .cashtag:
        if let value = entity.value, !value.isEmpty {
          verifiedCashtags[value.lowercased()] = value
        }
      default:
        break
      }
    }
    for run in originalRendered.runs {
      switch run.target {
      case .user(let id, let name) where !name.isEmpty:
        let key = name.lowercased()
        if let existing = verifiedMentions[key] {
          verifiedMentions[key] = (existing.name, existing.targetID ?? id)
        } else {
          verifiedMentions[key] = (name, id)
        }
      case .hashtag(let tag) where !tag.isEmpty:
        verifiedHashtags[tag.lowercased()] = verifiedHashtags[tag.lowercased()] ?? tag
      case .cashtag(let tag) where !tag.isEmpty:
        verifiedCashtags[tag.lowercased()] = verifiedCashtags[tag.lowercased()] ?? tag
      default:
        break
      }
    }

    let translatedNSString = translatedText as NSString
    let fullRange = NSRange(location: 0, length: translatedNSString.length)

    if !verifiedMentions.isEmpty, let regex = Self.mentionRegex {
      for match in regex.matches(in: translatedText, range: fullRange) {
        let token = translatedNSString.substring(with: match.range(at: 1))
        guard token.utf8.count <= 15, let allowed = verifiedMentions[token.lowercased()] else {
          continue
        }
        result.append(
          TextEntity(
            range: TextOffsets(match.range.location, NSMaxRange(match.range)),
            kind: .mention, textRevision: revision, value: allowed.name,
            targetID: allowed.targetID))
      }
    }
    result += Self.hashtagEntities(
      in: translatedText, known: verifiedHashtags, revision: revision)
    if !verifiedCashtags.isEmpty, let regex = Self.cashtagRegex {
      for match in regex.matches(in: translatedText, range: fullRange) {
        let token = translatedNSString.substring(with: match.range(at: 1))
        guard let allowed = verifiedCashtags[token.lowercased()] else { continue }
        result.append(
          TextEntity(
            range: TextOffsets(match.range.location, NSMaxRange(match.range)),
            kind: .cashtag, textRevision: revision, value: allowed))
      }
    }
    return result
  }

  private static let mentionRegex = try? NSRegularExpression(
    pattern: #"(?<![\p{L}\p{N}_])[@＠]([A-Za-z0-9_]+)"#)
  private static let cashtagRegex = try? NSRegularExpression(
    pattern: #"(?<![\p{L}\p{N}_])[$＄]([A-Za-z][A-Za-z0-9_]{0,14})"#)

  /// Every standalone occurrence of `raw`: not preceded or followed by a character that could
  /// continue a URL.
  static func urlEntities(
    in text: String, raw: String?, expanded: String?, display: String?,
    revision: String, associatedAttachment: Bool = false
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
            rawURL: raw, expandedURL: expanded, display: display,
            associatedAttachment: associatedAttachment))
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
  package static let stratoProvider = "x-strato"

  package static func isX(_ key: String) -> Bool {
    key == xProvider || key == stratoProvider
  }
  package static let deviceArticleProvider = "apple-article"
}

/// A post or quote body to translate using the selected provider.
/// Built-in X translates by post ID; cloud providers translate `sourceText`.
public struct PostTranslationRequest: Sendable, Equatable {
  public let owner: AccountRef
  public let post: PostIdentity
  public let textRevision: String
  public let target: String
  public let sourceText: String?
  package enum Priority: Int, Sendable {
    case manual, visible, prefetch
  }
  package var priority: Priority = .manual
  package var isReply = false
  package var isArticle = false
  package var articleSourceLanguage: String?
  public let providerKey: String
  public let configurationFingerprint: String

  public init(
    owner: AccountRef,
    post: PostIdentity,
    textRevision: String,
    target: String,
    sourceText: String? = nil,
    providerKey: String = Translation.xProvider,
    configurationFingerprint: String = "x-v1"
  ) {
    self.owner = owner
    self.post = post
    self.textRevision = textRevision
    self.target = target
    self.sourceText = sourceText
    self.providerKey = providerKey
    self.configurationFingerprint = configurationFingerprint
  }
}

public enum PostTranslationError: Error, Sendable, Equatable {
  /// The provider has no reviewed request description or selected service yet; nothing was sent.
  case unavailable
  /// Generic translation failure (e.g. X translation error).
  case failed
  /// Cloud service destination has not been explicitly authorized by the user; nothing was sent.
  case unauthorized
  /// Cloud service API key is missing from local Keychain; nothing was sent.
  case missingAPIKey
  /// Provider rejected credentials (HTTP 401/403).
  case authentication
  /// Endpoint URL, redirect refusal, or model identifier was rejected (HTTP 400/404/422 or invalid URL).
  case endpointOrModel
  /// Provider reported quota exhaustion or rate limiting (HTTP 429/456/529).
  case quotaOrRateLimit
  case cooldown(until: Date)
  /// Provider returned unreadable, empty, blocked, or oversized output.
  case invalidOutput
  /// Network, timeout, or upstream server failure.
  case network
}

public protocol PostTranslating: Sendable {
  func translate(_ request: PostTranslationRequest) async throws(PostTranslationError)
    -> Translation
  func translate(
    _ request: PostTranslationRequest, forceRefresh: Bool
  ) async throws(PostTranslationError) -> Translation
  /// A translation already held in memory for `request`, read without waiting, so a row can
  /// draw it in its first frame instead of swapping it in.
  func cachedTranslation(for request: PostTranslationRequest) -> Translation?
}

extension PostTranslating {
  public func cachedTranslation(for request: PostTranslationRequest) -> Translation? { nil }

  public func translate(
    _ request: PostTranslationRequest, forceRefresh: Bool
  ) async throws(PostTranslationError) -> Translation {
    try await translate(request)
  }
}

/// X's built-in translation (X-REST-32), as the web client was observed sending it on 2026-09-28:
/// a POST whose body is JSON text sent as `text/plain`, naming the content type, the post ID and
/// the lowercase target language. X answers with one JSON object per line: pieces of the
/// translated text in order, then its entities.
public enum XPostTranslation {
  package static func target(for language: String, provider: String) -> String {
    if provider == Translation.xProvider { return target(for: language) }
    guard provider == Translation.stratoProvider else { return language }
    switch language.lowercased() {
    case "zh-hans", "zh-cn", "zh": return "zh-cn"
    case "zh-hant", "zh-tw": return "zh-tw"
    default: return language.lowercased()
    }
  }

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
