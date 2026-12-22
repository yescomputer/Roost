import Foundation
import RoostDomain
import RoostIdentity
import SwiftUI

/// Hash the exact saved body, never the current live post or the search index. No network
/// request or translated text is added to the reading history database.
nonisolated struct HistoryTranslationLookup: Equatable, Sendable {
  let request: PostTranslationRequest
  let original: String
  let language: String?
  let skipped: TranslationSkipLanguages

  init?(entry: ReadingHistoryEntry, account: AccountRef, settings: AutomaticTranslationSettings?) {
    guard let settings, entry.status == .saved, let content = entry.content,
      let text = content.text, !text.isEmpty,
      content.isReply == true ? settings.replies : settings.timeline
    else { return nil }
    original = text
    language = content.language
    skipped = settings.skipped
    request = PostTranslationRequest(
      owner: account, post: entry.id, textRevision: Translation.revision(of: text),
      target: XPostTranslation.target(for: settings.target, provider: settings.provider),
      providerKey: settings.provider, configurationFingerprint: settings.fingerprint)
  }

  @concurrent func read(from cache: any PostTranslationPrefetching) async -> String? {
    guard !Task.isCancelled, let value = await cache.savedTranslation(for: request),
      value.provider == request.providerKey, value.applies(to: request.textRevision)
    else { return nil }
    if !skipped.codes.isEmpty {
      let source = TranslationLanguageDetector.resolveSourceLanguage(
        declared: language, embeddedSource: value.detectedSource, text: original)
      if skipped.shouldSkip(sourceLanguage: source) { return nil }
    }
    return value.preview(shownOriginal: original)
  }
}

struct HistorySummaryText: View {
  let entry: ReadingHistoryEntry
  let account: AccountRef
  let original: String
  @Environment(\.readingServices) private var services
  @Environment(\.readingDisplay.typography) private var typography
  @State private var result: (lookup: HistoryTranslationLookup, text: String)?

  var body: some View {
    let settings = services.translationSettings
    let policy = AutomaticTranslationSettings(services.preferences, settings, ahead: false)
    let lookup =
      settings?.clearingCache == true
      ? nil
      : HistoryTranslationLookup(entry: entry, account: account, settings: policy)
    let translated = result?.lookup == lookup ? result?.text : nil
    VStack(alignment: .leading, spacing: ReadingStyle.inlineGap) {
      if translated == nil || services.preferences?.translationDisplayMode == .bilingual {
        summary(original)
      }
      if let translated {
        summary(translated)
          .padding(.leading, ReadingStyle.inlineGap)
          .overlay(alignment: .leading) {
            Capsule().fill(.tertiary).frame(width: PostRowMetrics.bilingualBarWidth)
          }
      }
    }
    .task(id: lookup) {
      result = nil
      guard let lookup, let cache = services.postTranslator as? any PostTranslationPrefetching,
        let text = await lookup.read(from: cache), !Task.isCancelled
      else { return }
      result = (lookup, text)
    }
  }

  /// Blank lines say nothing in a four-line preview, and trailing ones only made some rows
  /// taller than others.
  nonisolated static func preview(_ text: String) -> String {
    text.split(whereSeparator: \.isNewline)
      .filter { !$0.allSatisfy(\.isWhitespace) }
      .joined(separator: "\n")
  }

  private func summary(_ body: String) -> some View {
    let text = Self.preview(body)
    return Text(verbatim: text).font(typography.body)
      .readingLineSpacing(text, size: typography.bodySize).lineLimit(4)
  }
}
