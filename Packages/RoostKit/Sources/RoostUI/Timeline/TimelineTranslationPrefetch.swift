import Foundation
import RoostDomain
import RoostIdentity

/// Capture the settings in the SwiftUI bridge. A preference change must invalidate queued
/// work even when the list and its visible rows haven't moved.
nonisolated struct AutomaticTranslationSettings: Equatable, Sendable {
  let timeline: Bool
  let replies: Bool
  let quotes: Bool
  let articles: Bool
  let articleProvider: String
  let articleFingerprint: String?
  let target: String
  let skipped: TranslationSkipLanguages
  let provider: String
  let fingerprint: String

  @MainActor init?(
    _ preferences: PreferencesModel?, _ settings: TranslationSettingsModel?,
    ahead: Bool = true, repliesOverride: Bool? = nil
  ) {
    guard let preferences, preferences.deviceState == .ready,
      preferences.automaticTranslation, !ahead || preferences.translateAhead,
      preferences.translationDisplayMode != .original
    else { return nil }
    if let settings, settings.loadState != .ready { return nil }
    let postsReady =
      settings?.isUsingCloudService != true || settings?.isActiveCloudServiceReadyForAuto == true
    timeline = postsReady && preferences.autoTranslateTimelinePosts
    replies = postsReady && (repliesOverride ?? preferences.autoTranslateReplies)
    quotes = postsReady && preferences.autoTranslateQuotes
    articles = preferences.autoTranslateArticles && (settings?.articleServiceReady ?? true)
    guard timeline || replies || quotes || articles else { return nil }
    let config = settings?.configuration ?? .default
    articleProvider = config.articleProviderKey
    articleFingerprint =
      config.service(forProviderKey: config.articleProviderKey)?.configurationFingerprint
    target = TranslationTargetLanguage.effectiveIdentifier(
      configured: preferences.translationTargetLanguage,
      preferredLocalization: Bundle.main.preferredLocalizations.first)
    skipped = preferences.translationSkipLanguages
    provider = config.effectiveProviderKey
    fingerprint = config.effectiveConfigurationFingerprint
  }
}

@MainActor
final class TimelineTranslationPrefetcher {
  struct Window: Equatable {
    let lastVisible: Int
    let version: UInt64
    let settings: AutomaticTranslationSettings
  }

  private var window: Window?
  private(set) var task: Task<Void, Never>?
  private var startOffset: CGFloat = 0

  func cancel() {
    task?.cancel()
    task = nil
    window = nil
  }

  /// Debounce changes of the bottom row, including rapid movement within a very tall row.
  /// Visible automatic translations get their 300 ms head start before speculative work.
  func schedule(
    _ next: Window, offset: CGFloat, viewport: CGFloat,
    work: @escaping @MainActor () async -> Void
  ) {
    guard window != next || abs(offset - startOffset) > viewport / 3 else { return }
    cancel()
    window = next
    startOffset = offset
    task = Task(priority: .utility) {
      do { try await Task.sleep(for: .milliseconds(450)) } catch { return }
      guard !Task.isCancelled else { return }
      await work()
    }
  }

  /// Count posts, not collection items. A conversation row can hold several posts.
  static func candidates(
    account: AccountRef, focalID: String?, rows: some Sequence<[TimelineChildRow]>
  ) -> [PostRowModel] {
    var posts: [PostRowModel] = []
    var seen: Set<PostIdentity> = []
    for children in rows {
      for child in children {
        guard case .post(let post) = child.content, post.owner == account,
          let id = post.id, id.postID != focalID, seen.insert(id).inserted
        else { continue }
        posts.append(post)
        if posts.count == 5 { return posts }
      }
    }
    return posts
  }

  private enum Candidate {
    case body(PostRowModel)
    case quote(PostRowModel)
    case paragraph(ArticleTranslationPlan)
  }

  static func warm(
    _ posts: [PostRowModel], translator: any PostTranslationPrefetching,
    preferences: PreferencesModel, settings: TranslationSettingsModel?,
    focal: FocalPostTranslation?, paragraphs: [ArticleTranslationPlan] = []
  ) async {
    var batch = posts[...]
    if let quota = settings?.quota, let provider = settings?.activeProviderKey,
      Translation.isX(provider), let account = posts.first?.owner.id
    {
      let budget = await quota.budget(for: account, provider: provider)
      batch = posts.prefix(budget.blockedUntil == nil ? budget.ahead : 0)
    }
    let candidates =
      paragraphs.map(Candidate.paragraph) + batch.map(Candidate.body)
      + batch.filter { $0.quote != nil }.map(Candidate.quote)
    await withTaskGroup(of: Void.self) { group in
      var running = 0
      var seen: Set<TranslationCacheKey> = []
      for candidate in candidates {
        if running == 2 {
          await group.next()
          running -= 1
        }
        guard !Task.isCancelled, preferences.translateAhead else { return }
        let request: PostTranslationRequest?
        switch candidate {
        case .body(let post):
          request = await PostTranslationSnapshot.prefetchRequest(
            post: post, preferences: preferences, translationSettings: settings,
            focalTranslation: focal)
        case .quote(let post):
          request = await QuoteTranslationSnapshot.prefetchRequest(
            post: post, preferences: preferences, settings: settings, focal: focal)
        case .paragraph(let plan):
          request = await plan.request()
        }
        guard !Task.isCancelled, let request, seen.insert(TranslationCacheKey(request)).inserted,
          translator.cachedTranslation(for: request) == nil
        else { continue }
        group.addTask { await translator.prefetch(request) }
        running += 1
      }
    }
  }
}

extension QuoteTranslationSnapshot {
  static func prefetchRequest(
    post: PostRowModel, preferences: PreferencesModel, settings: TranslationSettingsModel?,
    focal: FocalPostTranslation? = nil
  ) async -> PostTranslationRequest? {
    guard post.available, !post.readOnlyHistory, post.filtered == nil,
      preferences.translateAhead, preferences.autoTranslateQuotes,
      post.allowsQuote(in: focal, preferences: preferences),
      let quote = post.quote, quote.available
    else { return nil }
    let model = PostTranslationModel()
    func input() -> PostTranslationInput {
      resolve(
        quote: quote, owner: post.owner, previewOnly: false, history: false,
        reply: post.isTranslationReply(in: focal),
        preferences: preferences, translationSettings: settings, translation: model
      ).input
    }
    var current = input()
    if let check = current.pendingLanguageCheck {
      guard let result = await TranslationLanguageDetector.detectOffMain(for: check.token)
      else { return nil }
      check.cacheTarget(result)
      current = input()
    }
    guard !Task.isCancelled, preferences.translateAhead, current.eligible, current.automatic,
      let request = current.request,
      PostTranslationModel.embeddedTranslation(for: request, in: current) == nil
    else { return nil }
    return request
  }
}

#if canImport(UIKit)
  import SwiftUI
  import UIKit

  extension TimelineCollectionViewController {
    func scheduleTranslationPrefetch(after lastVisible: Int?) {
      guard let input = currentInput, input.isPageVisible, input.isPageActive,
        input.environment.scenePhase == .active, !input.environment.timelineOverlayPresented,
        input.galleryItem == nil, let settings = input.environment.translationAhead,
        let lastVisible, lastVisible + 1 < appliedItems.count,
        collectionView.window != nil, collectionView.bounds.height > 0
      else {
        translationPrefetcher.cancel()
        return
      }
      translationPrefetcher.schedule(
        .init(lastVisible: lastVisible, version: input.snapshotVersion, settings: settings),
        offset: collectionView.contentOffset.y, viewport: collectionView.bounds.height
      ) { [weak self] in
        guard let input = self?.currentInput, self?.collectionView.window != nil,
          input.model.renderingID == input.renderingID,
          input.model.owns(query: input.query, account: input.account),
          let translator = input.environment.readingServices.postTranslator
            as? any PostTranslationPrefetching,
          let preferences = input.environment.readingServices.preferences,
          let batch = self?.translationCandidates(
            after: lastVisible, input: input, settings: settings)
        else { return }
        await TimelineTranslationPrefetcher.warm(
          batch.posts, translator: translator, preferences: preferences,
          settings: input.environment.readingServices.translationSettings,
          focal: input.environment.postContext.focalPostTranslation, paragraphs: batch.paragraphs)
      }
    }

    private func translationCandidates(
      after index: Int, input: TimelineCollectionInput, settings: AutomaticTranslationSettings
    ) -> (posts: [PostRowModel], paragraphs: [ArticleTranslationPlan]) {
      let upcoming = appliedItems.dropFirst(index + 1).lazy.compactMap { [appliedContents] in
        appliedContents[$0]
      }
      // Don't skip to replies many screens below an expanded article.
      if case .articleBlock = upcoming.first {
        guard settings.articles else { return ([], []) }
        var paragraphs: [ArticleTranslationPlan] = []
        for item in upcoming {
          guard case .articleBlock(let payload) = item, payload.post.owner == input.account
          else { break }
          if let plan = ArticleTranslationPlan(
            post: payload.post, block: payload.block, rendered: payload.rendered, settings: settings
          ) {
            paragraphs.append(plan)
            if paragraphs.count == 3 { break }
          }
        }
        return ([], paragraphs)
      }
      let rows = upcoming.prefix(while: { item in
        if case .articleBlock = item { return false }
        return true
      }).compactMap { item -> [TimelineChildRow]? in
        guard case .row(let payload) = item, !payload.mediaGrid, payload.section == .full
        else { return nil }
        return payload.row.children
      }
      let posts = TimelineTranslationPrefetcher.candidates(
        account: input.account, focalID: input.isDetailPage ? input.query.owner : nil, rows: rows)
      return (posts, [])
    }
  }
#endif
