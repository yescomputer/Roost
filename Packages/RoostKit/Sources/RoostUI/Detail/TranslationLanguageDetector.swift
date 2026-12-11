import Foundation
import NaturalLanguage
import RoostDomain

/// Resolves a post or quote's source language for automatic skip-source-language filtering.
/// Prefers X's declared post language or embedded translation metadata, falling back to on-device
/// `NLLanguageRecognizer` on the text body with URLs and @mentions stripped.
nonisolated enum TranslationLanguageDetector {
  static func resolveSourceLanguage(
    declared: String?,
    embeddedSource: String?,
    text: String?
  ) -> String? {
    if let normalized = TranslationSkipLanguages.normalizeCode(declared) {
      return normalized
    }
    if let normalized = TranslationSkipLanguages.normalizeCode(embeddedSource) {
      return normalized
    }
    guard let text else { return nil }
    return detect(in: text)
  }

  static func detect(in rawText: String) -> String? {
    let cleaned = strippingTokens(rawText)
    let letters = cleaned.unicodeScalars.filter { CharacterSet.letters.contains($0) }.count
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
