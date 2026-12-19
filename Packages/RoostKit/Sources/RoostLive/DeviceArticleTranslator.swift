import Foundation
import RoostDomain
import Translation

/// Never initiate a download or send text to another provider.
enum DeviceArticleTranslator {
  static func translate(_ request: PostTranslationRequest, texts: [String])
    async throws(PostTranslationError) -> [String]
  {
    guard let source = request.articleSourceLanguage, !Task.isCancelled else { throw .unavailable }
    let from = Locale.Language(identifier: source)
    let to = Locale.Language(identifier: request.target)
    guard await LanguageAvailability().status(from: from, to: to) == .installed,
      !Task.isCancelled
    else { throw .unavailable }
    let session = TranslationSession(installedSource: from, target: to)
    let inputs = texts.enumerated().map {
      TranslationSession.Request(sourceText: $0.element, clientIdentifier: String($0.offset))
    }
    let responses: [TranslationSession.Response]
    do {
      responses = try await session.translations(from: inputs)
    } catch {
      throw .failed
    }
    var values = Array(repeating: "", count: inputs.count)
    for response in responses {
      guard let id = response.clientIdentifier, let index = Int(id), values.indices.contains(index),
        values[index].isEmpty, !response.targetText.isEmpty
      else { throw .invalidOutput }
      values[index] = response.targetText
    }
    guard !values.contains("") else { throw .invalidOutput }
    return values
  }
}
