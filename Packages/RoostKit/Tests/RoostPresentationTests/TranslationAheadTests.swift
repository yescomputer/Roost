import Foundation
import RoostDomain
import RoostIdentity
import RoostText
import Testing

@testable import RoostUI

@MainActor
struct TranslationAheadTests {
  private let account = AccountRef(id: AccountID(userID: "ahead"), sessionGeneration: 1)

  private struct Store: PreferenceStoring {
    let values: [RoostDomain.PreferenceKey: String]
    func synchronize(_ owner: AccountRef) async {}
    func read(_ scope: PreferenceScope, owner: AccountRef?) async throws -> PreferenceSnapshot {
      PreferenceSnapshot(scope: scope, values: values)
    }
    func write(
      _ value: String, key: RoostDomain.PreferenceKey, scope: PreferenceScope, owner: AccountRef?
    ) async throws -> PreferenceSnapshot {
      throw PreferenceError.wrongScope
    }
  }

  private func preferences(_ values: [RoostDomain.PreferenceKey: String] = [:]) async
    -> PreferencesModel
  {
    let prefs = PreferencesModel(store: Store(values: values))
    await prefs.loadDevice()
    return prefs
  }

  private func post(_ id: String, owner: AccountRef? = nil, quote: QuoteRowModel? = nil)
    -> PostRowModel
  {
    PostRowModel(
      id: PostIdentity(postID: id), owner: owner ?? account, revision: 1,
      author: nil, text: AttributedString("The spring flowers are blooming in our garden."),
      createdAt: nil, counts: [:], media: [], quote: quote, repostedBy: nil,
      article: nil, available: true, language: "en")
  }

  @Test func defaultAndDisabledSettings() async {
    let prefs = await preferences()
    #expect(prefs.translateAhead)
    #expect(
      prefs.autoTranslateTimelinePosts && !prefs.autoTranslateReplies && prefs.autoTranslateQuotes)
    #expect(PreferenceGroup.translation.keys.contains(.translateAhead))
    #expect(AutomaticTranslationSettings(prefs, nil) != nil)
    for values: [RoostDomain.PreferenceKey: String] in [
      [.automaticTranslation: "off"], [.translateAhead: "off"],
      [.translationDisplayMode: "original"],
      [
        .autoTranslateTimelinePosts: "off", .autoTranslateReplies: "off",
        .autoTranslateQuotes: "off", .autoTranslateArticles: "off",
      ],
    ] {
      let disabled = await preferences(values)
      #expect(AutomaticTranslationSettings(disabled, nil) == nil)
    }
  }

  @Test func countsFiveDistinctPostsAcrossConversationRows() {
    func child(_ id: String, owner: AccountRef? = nil) -> TimelineChildRow {
      TimelineChildRow(id: id, content: .post(post(id, owner: owner)))
    }
    let other = AccountRef(id: account.id, sessionGeneration: 2)
    let rows = [
      [child("focal"), child("old", owner: other)],
      [child("a"), child("b")], [child("a"), child("c")],
      [child("d"), child("e"), child("f")],
    ]
    let posts = TimelineTranslationPrefetcher.candidates(
      account: account, focalID: "focal", rows: rows)
    #expect(posts.compactMap { $0.id?.postID } == ["a", "b", "c", "d", "e"])
  }

  @Test func checksReplyScopeAndLanguageBeforeRequesting() async {
    let prefs = await preferences([
      .autoTranslateTimelinePosts: "off", .autoTranslateReplies: "on",
      .translationTargetLanguage: "zh-Hans",
      .translationSkipLanguages: TranslationSkipLanguages(["ja"]).storedValue,
    ])
    let focal = FocalPostTranslation(
      owner: account, post: PostIdentity(postID: "focal"), model: PostTranslationModel())
    func request(_ post: PostRowModel, detail: Bool = true) async -> PostTranslationRequest? {
      await PostTranslationSnapshot.prefetchRequest(
        post: post, preferences: prefs, translationSettings: nil,
        focalTranslation: detail ? focal : nil)
    }
    var row = post("a")
    #expect(await request(row, detail: false) == nil)
    #expect(await request(row)?.target == "zh-cn")
    row.language = "ja"
    #expect(await request(row) == nil)
    row.language = nil
    #expect(await request(row) != nil)
    #expect(row.cachedSourceLanguage != nil)
    row.translatable = false
    #expect(await request(row) == nil)
    row.translation = PostTranslation(text: "春暖花开", sourceLanguage: "en", destinationLanguage: "zh")
    #expect(await request(row) == nil)
    row.translation = nil
    row.translatable = true
    row.filtered = FilterNotice(rule: "test", source: "test", summary: "test")
    #expect(await request(row) == nil)
  }

  @Test func fastScrollingReplacesPendingWindowAndLeavingCancelsIt() async throws {
    let settings = try #require(AutomaticTranslationSettings(await preferences(), nil))
    let scheduler = TimelineTranslationPrefetcher()
    var started: [Int] = []
    for index in 0..<10 {
      scheduler.schedule(
        .init(lastVisible: index, version: 1, settings: settings),
        offset: CGFloat(index * 100), viewport: 600
      ) { started.append(index) }
    }
    let latest = try #require(scheduler.task)
    await latest.value
    #expect(started == [9])
    scheduler.schedule(
      .init(lastVisible: 10, version: 1, settings: settings), offset: 1_000, viewport: 600
    ) { started.append(10) }
    let leaving = try #require(scheduler.task)
    scheduler.cancel()
    await leaving.value
    #expect(leaving.isCancelled)
    #expect(started == [9])
  }

  private actor Source: PostTranslating {
    var calls: [String] = []
    var paused = true
    func release() { paused = false }

    func translate(_ request: PostTranslationRequest) async throws(PostTranslationError)
      -> RoostDomain.Translation
    {
      calls.append(request.post.postID)
      let deadline = ContinuousClock.now + .seconds(5)
      while paused && ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(5))
      }
      return RoostDomain.Translation(
        sourceRevision: request.textRevision, text: "春暖花开",
        detectedSource: "en", provider: request.providerKey)
    }
  }

  @Test func sharedTranslatorLimitsSpeculationAndLetsVisibleRequestsThrough() async throws {
    let source = Source()
    let translator = SharedPostTranslator(source: source)
    let prefs = await preferences()
    let rows = (1...5).map { post(String($0)) }
    let warm = Task {
      await TimelineTranslationPrefetcher.warm(
        rows, translator: translator, preferences: prefs, settings: nil, focal: nil)
    }
    let deadline = ContinuousClock.now + .seconds(3)
    while await source.calls.count < 2 && ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(5))
    }
    let extra = try #require(
      await PostTranslationSnapshot.prefetchRequest(
        post: post("extra"), preferences: prefs, translationSettings: nil, focalTranslation: nil))
    let queued = Task { await translator.prefetch(extra) }
    let visible = try #require(
      await PostTranslationSnapshot.prefetchRequest(
        post: post("visible"), preferences: prefs, translationSettings: nil, focalTranslation: nil))
    let foreground = Task { try await translator.translate(visible) }
    while await source.calls.count < 3 && ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(5))
    }
    #expect(await source.calls.sorted() == ["1", "2", "visible"])
    queued.cancel()
    await queued.value
    await source.release()
    _ = try await foreground.value
    await warm.value
    let model = PostTranslationModel()
    let input = PostTranslationSnapshot.resolve(
      post: rows[0], expanded: false, previewOnly: false, focalTranslation: nil,
      preferences: prefs, translationSettings: nil, translation: model
    ).input
    #expect(model.adoptReadyTranslation(input, translator: translator))
    #expect(model.attempt == nil)
    await TimelineTranslationPrefetcher.warm(
      rows, translator: translator, preferences: prefs, settings: nil, focal: nil)
    #expect(await source.calls.sorted() == ["1", "2", "3", "4", "5", "visible"])
  }
}

extension TranslationAheadTests {
  @Test func quotedPostsUseTheirOwnSettingsAndShareTheCache() async throws {
    let source = Source()
    await source.release()
    let shared = SharedPostTranslator(source: source)
    let prefs = await preferences([
      .autoTranslateTimelinePosts: "off", .autoTranslateReplies: "off",
      .autoTranslateArticles: "off", .translationTargetLanguage: "zh-Hans",
    ])
    #expect(AutomaticTranslationSettings(prefs, nil)?.quotes == true)
    var quote = QuoteRowModel(
      id: PostIdentity(postID: "quoted"), author: nil, text: AttributedString("A quote"),
      available: true, translatable: true, language: "en")
    let row = post("outer", quote: quote)
    await TimelineTranslationPrefetcher.warm(
      [row, post("outer-2", quote: quote)], translator: shared, preferences: prefs,
      settings: nil, focal: nil)
    #expect(await source.calls == ["quoted"])
    let model = PostTranslationModel()
    let input = QuoteTranslationSnapshot.resolve(
      quote: quote, owner: account, previewOnly: false, history: false,
      preferences: prefs, translationSettings: nil, translation: model
    ).input
    #expect(model.adoptReadyTranslation(input, translator: shared))
    let disabled = await preferences([.autoTranslateQuotes: "off"])
    let skipped = await preferences([.translationSkipLanguages: "en"])
    for policy in [disabled, skipped] {
      #expect(
        await QuoteTranslationSnapshot.prefetchRequest(
          post: row, preferences: policy, settings: nil) == nil)
    }
    quote.translation = PostTranslation(text: "引用", sourceLanguage: "en", destinationLanguage: "zh")
    #expect(
      await QuoteTranslationSnapshot.prefetchRequest(
        post: post("embedded", quote: quote), preferences: prefs, settings: nil) == nil)
    var hidden = row
    hidden.filtered = FilterNotice(rule: "hide", source: "test", summary: "test")
    #expect(
      await QuoteTranslationSnapshot.prefetchRequest(
        post: hidden, preferences: prefs, settings: nil) == nil)
  }

  private struct Cloud: TranslationConfigurationStoring, TranslationAPIKeyStoring,
    CloudTranslationTesting
  {
    var service: CloudTranslationService
    func load() async throws -> TranslationServiceConfiguration {
      .init(selection: .cloud(service.id), services: [service])
    }
    func save(_ configuration: TranslationServiceConfiguration) async throws {}
    func hasKey(for serviceID: UUID) async -> Bool { serviceID == service.id }
    func readKey(for serviceID: UUID) async throws -> String? { nil }
    func saveKey(_ key: String, for serviceID: UUID) async throws {}
    func removeKey(for serviceID: UUID) async throws {}
    func testConfiguration(
      _ service: CloudTranslationService, apiKey: String?, targetLanguage: String
    ) async -> Result<RoostDomain.Translation, PostTranslationError> { .failure(.unavailable) }
  }

  @Test func articleRoutesOnlyTextToTheSelectedServiceWithDistinctRevisions() async throws {
    let row = post("article")
    let text = "The spring flowers are blooming in our garden."
    let prefs = await preferences([.translationTargetLanguage: "zh-Hans"])
    func plan(
      _ kind: ArticleBlock.Kind, _ policy: AutomaticTranslationSettings?, body: String
    ) -> ArticleTranslationPlan? {
      let block = ArticleBlock(
        id: "block", kind: kind,
        text: TextDocument(rawText: body, textRevision: "same", indexUnit: .utf16),
        media: [], sources: [])
      return ArticleTranslationPlan(
        post: row, block: block, rendered: .init(attributed: AttributedString(body), cjk: false),
        settings: policy)
    }
    let policy = AutomaticTranslationSettings(prefs, nil)
    for kind: ArticleBlock.Kind in [.code, .unsupported, .media] {
      #expect(plan(kind, policy, body: text) == nil)
    }
    for kind: ArticleBlock.Kind in [.paragraph, .heading, .quote, .bullet, .numbered] {
      let request = try #require(await plan(kind, policy, body: text)?.request())
      #expect(request.providerKey == RoostDomain.Translation.deviceArticleProvider)
      #expect(request.articleSourceLanguage == "en")
      #expect(request.textRevision != row.textRevision)
      #expect(request.sourceText == text)
    }
    let skip = await preferences([
      .translationSkipLanguages: "en", .translationTargetLanguage: "zh-Hans",
    ])
    #expect(
      await plan(.paragraph, AutomaticTranslationSettings(skip, nil), body: text)?.request() == nil)
    let off = await preferences([.autoTranslateArticles: "off"])
    #expect(plan(.paragraph, AutomaticTranslationSettings(off, nil), body: text) == nil)
    var service = CloudTranslationService(name: "Test", kind: .deepL)
    func cloudPolicy() async -> AutomaticTranslationSettings? {
      let cloud = Cloud(service: service)
      let settings = TranslationSettingsModel(configStore: cloud, keyStore: cloud, tester: cloud)
      await settings.load()
      return AutomaticTranslationSettings(prefs, settings)
    }
    #expect(await cloudPolicy() == nil)
    service.authorizedDestination = service.normalizedDestination
    let cloud = try #require(await cloudPolicy())
    let a = try #require(await plan(.paragraph, cloud, body: text)?.request())
    let b = try #require(await plan(.paragraph, cloud, body: text + " Now.")?.request())
    #expect(a.providerKey == service.providerKey)
    #expect(a.configurationFingerprint == service.configurationFingerprint)
    #expect(a.sourceText == text)
    #expect(TranslationCacheKey(a) != TranslationCacheKey(b))
  }

  @Test func articleSelectionIsIndependentAndRequiresAnAuthorizedDestination() async throws {
    let service = CloudTranslationService(name: "Test", kind: .deepL)
    let store = Cloud(service: service)
    let model = TranslationSettingsModel(configStore: store, keyStore: store, tester: store)
    await model.load()
    let prefs = await preferences()
    #expect(model.configuration.articleSelection == .followPosts)
    #expect(await model.selectArticleService(.apple))
    let local = try #require(AutomaticTranslationSettings(prefs, model))
    #expect(local.articles && !local.timeline && !local.quotes && !local.replies)
    #expect(local.articleProvider == RoostDomain.Translation.deviceArticleProvider)
    #expect(model.configuration.selection == .cloud(service.id))

    #expect(await model.select(.x))
    #expect(await model.selectArticleService(.cloud(service.id)) == false)
    #expect(await model.selectArticleService(.cloud(service.id), authorizing: "wrong") == false)
    #expect(
      await model.selectArticleService(
        .cloud(service.id), authorizing: service.normalizedDestination))
    let cloud = try #require(AutomaticTranslationSettings(prefs, model))
    #expect(cloud.articles && cloud.timeline)
    #expect(cloud.provider == RoostDomain.Translation.stratoProvider)
    #expect(cloud.articleProvider == service.providerKey)
    #expect(cloud.articleFingerprint == service.configurationFingerprint)
    let saved = try JSONEncoder().encode(model.configuration)
    #expect(
      try JSONDecoder().decode(TranslationServiceConfiguration.self, from: saved)
        == model.configuration)
    #expect(await model.revokeAuthorization(service.id))
    let revoked = try #require(AutomaticTranslationSettings(prefs, model))
    #expect(!revoked.articles && revoked.timeline)
    #expect(await model.deleteService(service.id))
    #expect(model.configuration.articleSelection == .apple)
    #expect(model.configuration.selection == .x)
  }

  @Test func historyMatchesExactSavedTextAndNeverRequestsMissingTranslations() async throws {
    let source = Source()
    await source.release()
    let translator = SharedPostTranslator(source: source)
    let prefs = await preferences([.translateAhead: "off", .translationTargetLanguage: "zh-Hans"])
    let row = post("saved")
    let input = PostTranslationSnapshot.askedInput(
      post: row, expanded: false, previewOnly: false, focalTranslation: nil,
      preferences: prefs, translationSettings: nil, manual: false)
    let request = try #require(input.request)
    let text = try #require(row.text.map { String($0.characters) })
    func lookup(_ value: String, _ owner: AccountRef, _ prefs: PreferencesModel)
      -> HistoryTranslationLookup?
    {
      let entry = ReadingHistoryEntry(
        id: request.post, lastObservedAt: .now, observationOrder: 1,
        content: .init(
          text: value, authorName: nil, authorHandle: nil, kinds: [.text], language: "en"),
        status: .saved)
      return HistoryTranslationLookup(
        entry: entry, account: owner,
        settings: AutomaticTranslationSettings(prefs, nil, ahead: false))
    }
    let match = try #require(lookup(text, account, prefs))
    #expect(await match.read(from: translator) == nil)
    #expect(await source.calls.isEmpty)
    _ = try await translator.translate(request)
    #expect(await match.read(from: translator) == "春暖花开")
    #expect(await lookup(text + "!", account, prefs)?.read(from: translator) == nil)
    let other = AccountRef(id: account.id, sessionGeneration: 2)
    #expect(await lookup(text, other, prefs)?.read(from: translator) == nil)
    let skipped = await preferences([
      .translationTargetLanguage: "zh-Hans", .translationSkipLanguages: "en",
    ])
    #expect(await lookup(text, account, skipped)?.read(from: translator) == nil)
    let changed = await preferences([.translationTargetLanguage: "ja"])
    #expect(await lookup(text, account, changed)?.read(from: translator) == nil)
    await translator.clearAllCache()
    #expect(await match.read(from: translator) == nil)
    #expect(await source.calls == ["saved"])
  }
}

extension TranslationAheadTests {
  @Test func scopedRepliesIncludeNestedQuotesAndRestoreOnExit() async throws {
    let prefs = await preferences()
    let focal = FocalPostTranslation(
      owner: account, post: .init(postID: "root"), model: PostTranslationModel())
    var enabled = focal
    enabled.replies = true
    let quote = QuoteRowModel(
      id: .init(postID: "quote"), author: nil, text: AttributedString("English quote"),
      available: true, translatable: true, language: "en")
    var nested = post("child", quote: quote)
    nested.replyTo = .init(postID: "parent")
    for scope in [focal, enabled, focal] {
      let row = PostTranslationSnapshot.resolve(
        post: nested, expanded: false, previewOnly: false, focalTranslation: scope,
        preferences: prefs, translationSettings: nil, translation: PostTranslationModel())
      #expect(row.effectiveAutomatic == (scope.replies == true))
      let planned = await PostTranslationSnapshot.prefetchRequest(
        post: nested, preferences: prefs, translationSettings: nil, focalTranslation: scope)
      let quoted = await QuoteTranslationSnapshot.prefetchRequest(
        post: nested, preferences: prefs, settings: nil, focal: scope)
      #expect((planned?.isReply == true) == (scope.replies == true))
      #expect((quoted?.isReply == true) == (scope.replies == true))
    }
    #expect(!prefs.autoTranslateReplies)
    let selected = FocalPostTranslation(
      owner: account, post: try #require(nested.id), model: PostTranslationModel())
    let detail = PostTranslationSnapshot.resolve(
      post: nested, expanded: true, previewOnly: false, focalTranslation: selected,
      preferences: prefs, translationSettings: nil, translation: selected.model)
    #expect(detail.effectiveAutomatic)
    #expect(detail.request?.isReply == false)
  }

  @Test func manualRetryAndAutomaticUseIndependentRequests() async throws {
    let prefs = await preferences([.translationTargetLanguage: "zh-Hant"])
    let model = PostTranslationModel()
    let row = post("1")
    func snapshot() -> PostTranslationSnapshot {
      PostTranslationSnapshot.resolve(
        post: row, expanded: false, previewOnly: false, focalTranslation: nil, preferences: prefs,
        translationSettings: nil, translation: model)
    }
    let auto = snapshot().input
    let manual = PostTranslationSnapshot.askedInput(
      post: row, expanded: false, previewOnly: false, focalTranslation: nil, preferences: prefs,
      translationSettings: nil, translation: model)
    #expect(auto.request?.target == "zh-tw")
    #expect(manual.request?.target == "zh")
    #expect(auto.request?.providerKey == RoostDomain.Translation.stratoProvider)
    #expect(manual.request?.providerKey == RoostDomain.Translation.xProvider)
    let source = Source()
    await source.release()
    model.update(auto)
    model.startAutomatically()
    await model.run(using: source)
    #expect(snapshot().shownTranslation != nil)
    model.toggle(manual)
    #expect(model.state == .idle && model.attempt == nil)
    model.retry(manual)
    #expect(model.attempt?.forceRefresh == true)
    #expect(snapshot().request == manual.request)
    await model.run(using: source)
    #expect(snapshot().shownTranslation?.provider == RoostDomain.Translation.xProvider)
    #expect(await source.calls == ["1", "1"])
  }
}

extension TranslationAheadTests {
  @Test func stopAutomaticRepliesKeepsManualTranslationWithHiddenPreviewButton() async throws {
    let preferences = await preferences([.previewTranslation: "off"])
    let model = PostTranslationModel()
    let source = Source()
    await source.release()
    let row = post("reply")
    var focus = FocalPostTranslation(
      owner: account, post: .init(postID: "root"), model: PostTranslationModel(), replies: true)
    func snapshot() -> PostTranslationSnapshot {
      PostTranslationSnapshot.resolve(
        post: row, expanded: false, previewOnly: false,
        focalTranslation: focus, preferences: preferences, translationSettings: nil,
        translation: model)
    }
    func manual() -> PostTranslationInput {
      PostTranslationSnapshot.askedInput(
        post: row, expanded: false, previewOnly: false,
        focalTranslation: focus, preferences: preferences, translationSettings: nil,
        translation: model)
    }
    model.update(snapshot().input)
    model.startAutomatically()
    await model.run(using: source)
    #expect(snapshot().shownTranslation?.provider == RoostDomain.Translation.stratoProvider)
    model.toggle(manual())
    model.toggle(manual())
    await model.run(using: source)
    focus.replies = false
    model.update(snapshot().input)
    #expect(!snapshot().effectiveAutomatic)
    #expect(snapshot().shownTranslation?.provider == RoostDomain.Translation.xProvider)
    #expect(snapshot().hasTranslationControls)
    model.toggle(manual())
    #expect(!snapshot().hasTranslationControls && snapshot().shownTranslation == nil)
    #expect(await source.calls.count == 2)
  }
}
