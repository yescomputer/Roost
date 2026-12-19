import Foundation
import RoostDomain
import RoostIdentity
import RoostText
import SwiftUI

/// The article and the post share an identity but must never share a translation revision.
nonisolated struct ArticleTranslationPlan: Equatable, Sendable {
  let owner: AccountRef
  let postID: PostIdentity
  let revision: String
  let text: String
  let declaredLanguage: String?
  let settings: AutomaticTranslationSettings

  init?(
    post: PostRowModel, block: ArticleBlock, rendered: RenderedArticleBlockText,
    settings: AutomaticTranslationSettings?
  ) {
    guard let settings, settings.articles, let id = post.id, post.available,
      !post.readOnlyHistory, post.filtered == nil, block.embeddedPost == nil
    else { return nil }
    switch block.kind {
    case .code, .media, .unsupported: return nil
    case .paragraph, .heading, .bullet, .numbered, .quote: break
    }
    let text = String(rendered.attributed.characters)
    guard text.unicodeScalars.contains(where: CharacterSet.letters.contains) else { return nil }
    self.text = text
    self.settings = settings
    owner = post.owner
    postID = id
    declaredLanguage = post.language
    revision = "article:v2:" + Translation.revision(of: text)
  }

  @concurrent func request() async -> PostTranslationRequest? {
    guard !Task.isCancelled else { return nil }
    // X may report the language of a post's teaser rather than its article body.
    let source =
      TranslationLanguageDetector.detect(in: text)
      ?? TranslationSkipLanguages.normalizeCode(declaredLanguage)
    let device = settings.articleProvider == Translation.deviceArticleProvider
    guard !Task.isCancelled, !settings.skipped.shouldSkip(sourceLanguage: source),
      !device || source != nil,
      source.map(XPostTranslation.target(for:)) != XPostTranslation.target(for: settings.target)
    else { return nil }
    var request = PostTranslationRequest(
      owner: owner, post: postID, textRevision: revision, target: settings.target,
      sourceText: text, providerKey: settings.articleProvider,
      configurationFingerprint: device
        ? "installed-v1-" + (source ?? "") : settings.articleFingerprint ?? "missing-service")
    request.isArticle = true
    if device { request.articleSourceLanguage = source }
    return request
  }
}

struct ArticleParagraphText: View {
  let post: PostRowModel
  let block: ArticleBlock
  let original: RenderedArticleBlockText
  @Environment(\.readingServices) private var services
  @Environment(\.readingDisplay.typography) private var typography
  @Environment(\.postContext.hostedCellVisibility) private var visibility
  @Environment(\.timelineExposureEnabled) private var exposed
  @Environment(\.scenePhase) private var scenePhase
  @State private var result: Result?
  @State private var retry = 0

  private struct Result {
    let plan: ArticleTranslationPlan
    let translation: RenderedArticleBlockText?
  }
  private struct Job: Equatable {
    let plan: ArticleTranslationPlan?
    let visible: Bool
    let retry: Int
  }

  var body: some View {
    let policy = AutomaticTranslationSettings(
      services.preferences, services.translationSettings, ahead: false)
    let plan = ArticleTranslationPlan(
      post: post, block: block, rendered: original, settings: policy)
    let job = Job(
      plan: plan, visible: visibility?.isVisibleAtTenth == true && exposed && scenePhase == .active,
      retry: retry)
    let current = result?.plan == plan ? result : nil
    let translated = current?.translation
    let bilingual = services.preferences?.translationDisplayMode == .bilingual
    VStack(alignment: .leading, spacing: ReadingStyle.inlineGap) {
      ArticleBlockText(
        kind: block.kind, ordinal: block.ordinal, headingLevel: block.headingLevel,
        rendered: bilingual ? original : (translated ?? original), typography: typography
      ).equatable()
      if bilingual, let translated {
        ArticleBlockText(
          kind: block.kind == .heading ? .heading : .paragraph, ordinal: nil,
          headingLevel: block.headingLevel, rendered: translated, typography: typography
        ).equatable()
          .padding(.leading, ReadingStyle.inlineGap)
          .overlay(alignment: .leading) {
            Capsule().fill(.tertiary).frame(width: PostRowMetrics.bilingualBarWidth)
          }
      }
      if current != nil && translated == nil {
        Button("Retry translation", systemImage: "arrow.clockwise") {
          result = nil
          retry &+= 1
        }.font(typography.metadata).minimumTapTarget(alignment: .leading)
      }
    }
    .task(id: job) {
      guard let plan, let translator = services.postTranslator else {
        result = nil
        return
      }
      guard job.visible, result?.plan != plan, let request = await plan.request(),
        !Task.isCancelled
      else { return }
      if let saved = translator.cachedTranslation(for: request) {
        show(saved, for: plan)
        return
      }
      do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
      guard !Task.isCancelled else { return }
      do {
        let value = try await translator.translate(request)
        guard !Task.isCancelled else { return }
        show(value, for: plan)
      } catch PostTranslationError.unavailable {
        // An uninstalled language pair leaves the original intact, without a prompt per row.
        return
      } catch {
        guard !Task.isCancelled else { return }
        result = Result(plan: plan, translation: nil)
      }
    }
  }

  private func show(_ value: RoostDomain.Translation, for plan: ArticleTranslationPlan) {
    guard value.applies(to: plan.revision) else { return }
    result = Result(
      plan: plan,
      translation: RenderedArticleBlockText(
        attributed: value.rendered(original: block.text),
        cjk: ReadingLineHeight.isCJKDominant(value.text.prefix(400))))
  }
}
