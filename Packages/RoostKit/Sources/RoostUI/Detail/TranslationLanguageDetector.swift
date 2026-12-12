import Foundation
import NaturalLanguage
import RoostDomain
import RoostIdentity

/// Resolves a post or quote's source language for automatic skip-source-language filtering.
/// Prefers X's declared post language or embedded translation metadata, falling back to on-device
/// `NLLanguageRecognizer` on the text body with URLs and @mentions stripped.
nonisolated enum TranslationLanguageDetector {
  /// Returns a normalized source language code when declared post metadata or embedded
  /// translation metadata already identifies it, without inspecting body text.
  static func knownSourceLanguage(
    declared: String?,
    embeddedSource: String?
  ) -> String? {
    if let normalized = TranslationSkipLanguages.normalizeCode(declared) {
      return normalized
    }
    if let normalized = TranslationSkipLanguages.normalizeCode(embeddedSource) {
      return normalized
    }
    return nil
  }

  static func resolveSourceLanguage(
    declared: String?,
    embeddedSource: String?,
    text: String?
  ) -> String? {
    if let known = knownSourceLanguage(declared: declared, embeddedSource: embeddedSource) {
      return known
    }
    guard let text else { return nil }
    return detect(in: text)
  }

  /// Resolves an unknown source language off the caller's actor (specifically off `MainActor`),
  /// including plain-text extraction and revision hashing on the concurrent executor.
  /// Returns `nil` if cancelled so callers never cache a cancelled lookup as an undetermined
  /// language.
  @concurrent nonisolated static func detectOffMain(
    for token: PostTranslationLanguageToken,
    detect: @Sendable (String) -> String? = Self.detect(in:)
  ) async -> PostTranslationLanguageDetectionResult? {
    guard !Task.isCancelled else { return nil }
    let raw = String(token.text.characters)
    guard !Task.isCancelled else { return nil }
    let revision = RoostDomain.Translation.revision(of: raw)
    if let known = knownSourceLanguage(
      declared: token.declaredLanguage, embeddedSource: token.embeddedSourceLanguage)
    {
      guard !Task.isCancelled else { return nil }
      return PostTranslationLanguageDetectionResult(language: known, textRevision: revision)
    }
    let detected = detect(raw)
    guard !Task.isCancelled else { return nil }
    return PostTranslationLanguageDetectionResult(language: detected, textRevision: revision)
  }

  static func detect(in rawText: String) -> String? {
    let cleaned = strippingTokens(rawText)
    var letters = 0
    for scalar in cleaned.unicodeScalars where CharacterSet.letters.contains(scalar) {
      letters += 1
      if letters == 12 { break }
    }
    guard letters >= 4 else { return nil }
    let recognizer = NLLanguageRecognizer()
    recognizer.processString(cleaned)
    let hypotheses = recognizer.languageHypotheses(withMaximum: 1)
    guard let (language, confidence) = hypotheses.first,
      language != .undetermined
    else { return nil }
    // Short text needs higher confidence; longer text is reliable at moderate confidence.
    let threshold: Double = letters < 12 ? 0.8 : 0.55
    guard confidence >= threshold else { return nil }
    return TranslationSkipLanguages.normalizeCode(language.rawValue)
  }

  private static func strippingTokens(_ text: String) -> String {
    let ns = text as NSString
    var result = text
    if let regex = tokenRegex {
      result = regex.stringByReplacingMatches(
        in: text, range: NSRange(location: 0, length: ns.length), withTemplate: " ")
    }
    return result.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private static let tokenRegex = try? NSRegularExpression(
    pattern: #"https?://\S+|[@＠][A-Za-z0-9_]+|[#＃][\p{L}\p{M}\p{N}_]+|[$＄][A-Za-z][A-Za-z0-9_]*"#,
    options: [.caseInsensitive])
}

/// Only unknown-language rows that need a check allocate an identity. A copied row
/// keeps the identity across likes and other changes unrelated to the text.
nonisolated enum SourceLanguageMemo: Sendable {
  nonisolated final class Identity: Sendable {}

  case missing
  case pending(Identity)
  case resolved(String?)

  var value: String?? {
    guard case .resolved(let language) = self else { return nil }
    return .some(language)
  }

  mutating func identity() -> Identity {
    if case .pending(let identity) = self { return identity }
    let identity = Identity()
    if case .missing = self { self = .pending(identity) }
    return identity
  }
}

/// Content-scoped identity for a single row's pending source-language detection.
/// Equality tracks account/session, post identity, body text, and metadata that affect language
/// resolution while ignoring unrelated row state (counts, viewer flags, geometry).
nonisolated struct PostTranslationLanguageToken: Sendable, Equatable {
  let owner: AccountRef
  let post: PostIdentity
  let text: AttributedString
  let declaredLanguage: String?
  let embeddedSourceLanguage: String?
  let identity: SourceLanguageMemo.Identity

  static func == (lhs: Self, rhs: Self) -> Bool {
    guard lhs.owner == rhs.owner, lhs.post == rhs.post,
      lhs.declaredLanguage == rhs.declaredLanguage,
      lhs.embeddedSourceLanguage == rhs.embeddedSourceLanguage
    else { return false }
    // Translation revisions hash exact UTF-8. AttributedString equality also accepts
    // canonically equivalent spellings, which can have different revision hashes.
    return lhs.identity === rhs.identity
      || lhs.text.unicodeScalars.elementsEqual(rhs.text.unicodeScalars)
  }
}

/// Completed off-main language detection output paired with the text revision computed from the
/// same extracted string.
nonisolated struct PostTranslationLanguageDetectionResult: Sendable, Equatable {
  let language: String?
  let textRevision: String
}

/// Pending skip-language detection job carried by `PostTranslationInput` until the row's unknown
/// source language is resolved off the main actor.
nonisolated final class PostTranslationLanguageCheck: Sendable, Equatable {
  let token: PostTranslationLanguageToken
  let skipLanguages: TranslationSkipLanguages
  let cacheTarget: SourceLanguageCacheTarget

  init(
    token: PostTranslationLanguageToken, skipLanguages: TranslationSkipLanguages,
    cacheTarget: @escaping SourceLanguageCacheTarget
  ) {
    self.token = token
    self.skipLanguages = skipLanguages
    self.cacheTarget = cacheTarget
  }

  static func == (lhs: PostTranslationLanguageCheck, rhs: PostTranslationLanguageCheck) -> Bool {
    lhs === rhs || (lhs.token == rhs.token && lhs.skipLanguages == rhs.skipLanguages)
  }
}

nonisolated enum SourceLanguageLookup: Sendable, Equatable {
  case resolved(String?)
  case pending
}

typealias SourceLanguageCacheTarget = @Sendable (PostTranslationLanguageDetectionResult) -> Void

nonisolated protocol TranslationLanguageSource {
  var id: PostIdentity? { get }
  var text: AttributedString? { get }
  var language: String? { get }
  var translation: PostTranslation? { get }
  var cachedSourceLanguage: String?? { get }
  var sourceIdentity: SourceLanguageMemo.Identity { get }
  var sourceLanguageCacheTarget: SourceLanguageCacheTarget { get }
}

extension TranslationLanguageSource {
  nonisolated var knownOrCachedSourceLanguage: SourceLanguageLookup {
    if let known = TranslationLanguageDetector.knownSourceLanguage(
      declared: language, embeddedSource: translation?.sourceLanguage)
    {
      return .resolved(known)
    }
    if let cached = cachedSourceLanguage { return .resolved(cached) }
    return text?.characters.isEmpty == false ? .pending : .resolved(nil)
  }
}

/// The post and quote use the same skip policy. A pending check cannot produce an automatic
/// translation request until the visible row has a result.
enum AutomaticResolution {
  case disabled, enabled
  case pending(PostTranslationLanguageCheck)

  var isEnabled: Bool {
    if case .enabled = self { return true }
    return false
  }

  var pendingCheck: PostTranslationLanguageCheck? {
    if case .pending(let check) = self { return check }
    return nil
  }

  static func resolve(
    _ row: some TranslationLanguageSource, owner: AccountRef, skipped: TranslationSkipLanguages?,
    translation: PostTranslationModel?, sourceLanguage: (() -> String?)?, mayDetect: Bool
  ) -> Self {
    guard let skipped, !skipped.codes.isEmpty else { return .enabled }
    func decision(_ code: String?) -> Self {
      skipped.shouldSkip(sourceLanguage: code) ? .disabled : .enabled
    }
    if let sourceLanguage { return decision(sourceLanguage()) }
    if case .resolved(let language) = row.knownOrCachedSourceLanguage {
      return decision(language)
    }
    guard let id = row.id, let text = row.text else { return .disabled }
    let token = PostTranslationLanguageToken(
      owner: owner, post: id, text: text, declaredLanguage: row.language,
      embeddedSourceLanguage: row.translation?.sourceLanguage, identity: row.sourceIdentity)
    if let cached = translation?.detection(for: token, observing: mayDetect) {
      row.sourceLanguageCacheTarget(cached)
      return decision(cached.language)
    }
    guard mayDetect else { return .disabled }
    return .pending(
      PostTranslationLanguageCheck(
        token: token, skipLanguages: skipped, cacheTarget: row.sourceLanguageCacheTarget))
  }
}
