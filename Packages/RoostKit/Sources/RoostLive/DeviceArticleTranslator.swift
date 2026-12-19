import Foundation
import RoostDomain
import Translation

/// X only accepts post IDs. Article paragraphs use an installed language pair locally
/// when X is selected. Never initiate a download or send text to another provider.
enum DeviceArticleTranslator {
  static func translate(_ request: PostTranslationRequest)
    async throws(PostTranslationError) -> RoostDomain.Translation
  {
    guard let source = request.articleSourceLanguage, let text = request.sourceText,
      !text.isEmpty, !Task.isCancelled
    else { throw .unavailable }
    let from = Locale.Language(identifier: source)
    let to = Locale.Language(identifier: request.target)
    guard await LanguageAvailability().status(from: from, to: to) == .installed,
      !Task.isCancelled
    else { throw .unavailable }
    let session = TranslationSession(installedSource: from, target: to)
    do {
      let result = try await session.translate(text)
      guard !result.targetText.isEmpty else { throw PostTranslationError.invalidOutput }
      return RoostDomain.Translation(
        sourceRevision: request.textRevision, text: result.targetText,
        detectedSource: source, provider: request.providerKey)
    } catch {
      throw .failed
    }
  }
}
