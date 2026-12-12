import Foundation
import Observation
import RoostDomain
import RoostIdentity
import RoostPersistence
import RoostProtocol
import RoostTestSupport
import RoostText
import Synchronization
import Testing

@testable import RoostUI

@MainActor struct PostTranslationModelTests {
  private final class Redraws: Sendable {
    let count = Mutex(0)
  }
  private final class DetectionProbe: Sendable {
    let ranOnMain = Mutex<[Bool]>([])
    let waitCalls = Mutex(0)
    let detectCalls = Mutex(0)
  }
  private nonisolated static func currentThreadIsMain() -> Bool {
    Thread.isMainThread
  }
  private actor Translator: PostTranslating {
    var requests: [PostTranslationRequest] = []
    let fails: Bool
    init(fails: Bool = false) { self.fails = fails }
    func translate(_ request: PostTranslationRequest) async throws(PostTranslationError)
      -> RoostDomain.Translation
    {
      requests.append(request)
      if fails { throw .failed }
      return RoostDomain.Translation(
        sourceRevision: request.textRevision, text: "译文", detectedSource: "ja", provider: "x")
    }
  }
  private actor DelayedTranslator: PostTranslating {
    let started = TestEvents<Void>()
    let release = TestSuspension()
    func translate(_ request: PostTranslationRequest) async throws(PostTranslationError)
      -> RoostDomain.Translation
    {
      started.send(())
      try? await release.wait()
      return RoostDomain.Translation(
        sourceRevision: request.textRevision, text: "old reply", detectedSource: nil, provider: "x")
    }
  }
  private func input(
    automatic: Bool = true, active: Bool = true, eligible: Bool = true,
    revision: String = "text-1", generation: UInt64 = 1, target: String = "zh",
    embedded: PostTranslation? = nil
  ) -> PostTranslationInput {
    PostTranslationInput(
      request: PostTranslationRequest(
        owner: AccountRef(
          id: AccountID(userID: "translation-reader"), sessionGeneration: generation),
        post: PostIdentity(postID: "post"), textRevision: revision, target: target),
      embedded: embedded, automatic: automatic, eligible: eligible, active: active)
  }

  /// A post renders before its first input arrives, and scrolling changes the input without
  /// changing what the post shows; only a change in what it shows may redraw it.
  @Test func postsRedrawForTranslationStateButNotForVisibilityChanges() {
    let model = PostTranslationModel()
    let request = input().request
    let redraws = Redraws()
    withObservationTracking {
      _ = model.displayState(for: request)
    } onChange: {
      redraws.count.withLock { $0 += 1 }
    }
    model.update(input(active: false))
    model.update(input(active: true))
    #expect(redraws.count.withLock { $0 } == 0)
    model.toggle(input())
    #expect(redraws.count.withLock { $0 } == 1)
    #expect(model.displayState(for: request) == .translating)
  }

  @Test func automaticReadsRequireOptInVisibleEligiblePostsAndManualHideWins() async {
    let source = Translator()
    let model = PostTranslationModel()
    for blocked in [input(automatic: false), input(active: false), input(eligible: false)] {
      model.update(blocked)
      model.startAutomatically()
      await model.run(using: source)
      #expect(model.state == .idle)
    }
    #expect(await source.requests.isEmpty)
    model.update(input())
    model.startAutomatically()
    await model.run(using: source)
    #expect(model.state.visibleTranslation(for: "text-1")?.text == "译文")
    model.toggle(input())
    model.update(input(active: false))
    model.update(input())
    model.startAutomatically()
    await model.run(using: source)
    #expect(model.state == .idle)
    #expect(await source.requests.count == 1)
  }

  @Test func matchingEmbeddedTranslationDoesNotRequestAndSwitchingOffRestoresOriginal() async {
    let source = Translator()
    let model = PostTranslationModel()
    model.update(
      input(
        embedded: PostTranslation(
          text: "X 附带的译文", sourceLanguage: "ja", destinationLanguage: "zh-Hans")))
    model.startAutomatically()
    await model.run(using: source)
    #expect(model.state.visibleTranslation(for: "text-1")?.text == "X 附带的译文")
    #expect(await source.requests.isEmpty)
    model.update(input(automatic: false))
    #expect(model.state == .idle)
    model.toggle(input(automatic: false))
    await model.run(using: source)
    #expect(await source.requests.count == 1)
  }

  @Test func failuresDoNotRetryOnEveryAppearanceButManualRetryRemainsAvailable() async {
    let source = Translator(fails: true)
    let model = PostTranslationModel()
    model.update(input())
    model.startAutomatically()
    await model.run(using: source)
    #expect(model.state == .failed)
    model.update(input(active: false))
    model.update(input())
    model.startAutomatically()
    await model.run(using: source)
    #expect(await source.requests.count == 1)
    model.retry(input())
    await model.run(using: source)
    #expect(await source.requests.count == 2)
  }

  @Test func newTextTargetOrSessionResetsDisclosureAndOffscreenCancelsAnAutomaticAttempt() async {
    let source = Translator()
    let model = PostTranslationModel()
    model.update(input())
    model.startAutomatically()
    #expect(model.attempt != nil)
    model.update(input(active: false))
    #expect(model.attempt == nil && model.state == .idle)
    for next in [input(), input(revision: "text-2"), input(generation: 2), input(target: "en")] {
      model.update(next)
      model.startAutomatically()
      await model.run(using: source)
      #expect(model.state.isShowing(for: next.request?.textRevision))
      model.toggle(next)
      #expect(model.state == .idle)
    }
    #expect(await source.requests.count == 4)
  }

  @Test(.timeLimit(.minutes(1))) func lateRepliesCannotRestoreHiddenTextOrCrossSessions()
    async throws
  {
    for replaceSession in [false, true] {
      let source = DelayedTranslator()
      let model = PostTranslationModel()
      model.update(input())
      model.startAutomatically()
      let running = Task { await model.run(using: source) }
      try await source.started.next()
      if replaceSession { model.update(input(generation: 2)) } else { model.toggle(input()) }
      source.release.release()
      await running.value
      #expect(model.state == .idle && model.attempt == nil)
    }
  }

  @Test func replacingReplyViewsKeepsDisclosureAndNeverExposesAnotherRequest() async {
    let source = Translator()
    let model = PostTranslationModel()
    let original = input(automatic: false)
    model.toggle(original)
    await model.run(using: source)
    for _ in 0..<3 {
      model.update(input(automatic: false, active: false))
      model.update(original)
      model.startAutomatically()
      await model.run(using: source)
      #expect(
        model.displayState(for: original.request).visibleTranslation(for: "text-1")?.text == "译文")
    }
    for changed in [input(revision: "text-2"), input(generation: 2), input(target: "en")] {
      #expect(model.displayState(for: changed.request) == .idle)
    }
    model.toggle(original)
    for _ in 0..<3 {
      model.update(input(active: false))
      model.update(input())
      model.startAutomatically()
      await model.run(using: source)
      #expect(model.state == .idle)
    }
    #expect(await source.requests.count == 1)
  }

  @Test(.timeLimit(.minutes(1))) func pageOwnedManualAttemptSurvivesReplyViewReplacement()
    async throws
  {
    let source = DelayedTranslator()
    let model = PostTranslationModel()
    let original = input(automatic: false)
    model.toggle(original)
    let running = Task { await model.run(using: source) }
    try await source.started.next()
    model.update(input(automatic: false, active: false))
    model.update(original)
    source.release.release()
    await running.value
    #expect(
      model.displayState(for: original.request).visibleTranslation(for: "text-1")?.text
        == "old reply")
  }

  @Test func focalTranslationCopyRequiresCurrentFocalTranslationAndOriginalCopyAlwaysUsesOriginal()
  {
    let owner = AccountRef(id: AccountID(userID: "translation-reader"), sessionGeneration: 1)
    let nextSession = AccountRef(id: owner.id, sessionGeneration: 2)
    let otherAccount = AccountRef(id: AccountID(userID: "other-reader"), sessionGeneration: 1)
    let focalID = PostIdentity(postID: "focal-post")
    let replyID = PostIdentity(postID: "reply-post")
    let originalText = "今日は新しい合成データで Roost を試しました。"
    let revision = RoostDomain.Translation.revision(of: originalText)
    let translatedText = "Tried Roost with new synthetic data today."
    let focalRow = PostRowModel(
      id: focalID, owner: owner, revision: 1, author: nil,
      text: AttributedString(originalText), createdAt: nil, counts: [:], media: [], quote: nil,
      repostedBy: nil, article: nil, available: true, translatable: true)
    let shown = RoostDomain.Translation(
      sourceRevision: revision, text: translatedText, detectedSource: "ja", provider: "x")

    #expect(PostTranslationCopy.originalText(for: focalRow) == originalText)
    #expect(
      PostTranslationCopy.focalTranslatedText(
        post: focalRow, expanded: true, focalOwner: owner, focalPost: focalID,
        shownTranslation: shown) == translatedText)
    // Original copy always stays original even while translation is visible.
    #expect(PostTranslationCopy.originalText(for: focalRow) == originalText)

    // Non-focal, mismatched post/account/session, hidden, empty, history, or unavailable return nil.
    #expect(
      PostTranslationCopy.focalTranslatedText(
        post: focalRow, expanded: false, focalOwner: owner, focalPost: focalID,
        shownTranslation: shown) == nil)
    #expect(
      PostTranslationCopy.focalTranslatedText(
        post: focalRow, expanded: true, focalOwner: owner, focalPost: replyID,
        shownTranslation: shown) == nil)
    #expect(
      PostTranslationCopy.focalTranslatedText(
        post: focalRow, expanded: true, focalOwner: nextSession, focalPost: focalID,
        shownTranslation: shown) == nil)
    #expect(
      PostTranslationCopy.focalTranslatedText(
        post: focalRow, expanded: true, focalOwner: otherAccount, focalPost: focalID,
        shownTranslation: shown) == nil)
    #expect(
      PostTranslationCopy.focalTranslatedText(
        post: focalRow, expanded: true, focalOwner: owner, focalPost: focalID,
        shownTranslation: nil) == nil)
    let blank = RoostDomain.Translation(
      sourceRevision: revision, text: "   \n ", detectedSource: "ja", provider: "x")
    #expect(
      PostTranslationCopy.focalTranslatedText(
        post: focalRow, expanded: true, focalOwner: owner, focalPost: focalID,
        shownTranslation: blank) == nil)
    var historyRow = focalRow
    historyRow.readOnlyHistory = true
    #expect(
      PostTranslationCopy.focalTranslatedText(
        post: historyRow, expanded: true, focalOwner: owner, focalPost: focalID,
        shownTranslation: shown) == nil)
  }

  @Test func cloudProviderIgnoresEmbeddedXTranslationAndRetranslateForcesRefresh() async {
    actor RefreshSpy: PostTranslating {
      var calls: [(PostTranslationRequest, Bool)] = []
      var errorToThrow: PostTranslationError?
      func setError(_ error: PostTranslationError?) { errorToThrow = error }
      func translate(_ request: PostTranslationRequest) async throws(PostTranslationError)
        -> RoostDomain.Translation
      {
        try await translate(request, forceRefresh: false)
      }
      func translate(
        _ request: PostTranslationRequest, forceRefresh: Bool
      ) async throws(PostTranslationError) -> RoostDomain.Translation {
        calls.append((request, forceRefresh))
        if let errorToThrow { throw errorToThrow }
        return RoostDomain.Translation(
          sourceRevision: request.textRevision,
          text: forceRefresh ? "Fresh cloud translation" : "Cloud translation",
          detectedSource: "ja", provider: request.providerKey, providerDisplayName: "My Claude")
      }
    }

    let spy = RefreshSpy()
    let model = PostTranslationModel()
    let cloudRequest = PostTranslationRequest(
      owner: AccountRef(id: AccountID(userID: "cloud-reader"), sessionGeneration: 1),
      post: PostIdentity(postID: "p-cloud"), textRevision: "rev-1", target: "en",
      sourceText: "こんにちは", providerKey: "cloud:11111111-1111-1111-1111-111111111111",
      configurationFingerprint: "fp-1")
    let cloudInput = PostTranslationInput(
      request: cloudRequest,
      embedded: PostTranslation(
        text: "X embedded should not be used", sourceLanguage: "ja", destinationLanguage: "en"),
      automatic: true, eligible: true, active: true)

    model.update(cloudInput)
    model.startAutomatically()
    await model.run(using: spy)
    #expect(model.state.visibleTranslation(for: "rev-1")?.text == "Cloud translation")
    #expect(model.state.visibleTranslation(for: "rev-1")?.providerDisplayName == "My Claude")
    #expect(await spy.calls.count == 1)
    #expect(await spy.calls.first?.1 == false)

    // Retranslate bypasses cache via forceRefresh: true.
    model.retranslate(cloudInput)
    await model.run(using: spy)
    #expect(model.state.visibleTranslation(for: "rev-1")?.text == "Fresh cloud translation")
    #expect(await spy.calls.last?.1 == true)

    // Unauthorized error is surfaced as actionable failure reason.
    await spy.setError(.unauthorized)
    model.retry(cloudInput)
    await model.run(using: spy)
    #expect(model.state == .failed)
    #expect(model.failureReason(for: cloudRequest) == .unauthorized)
  }

  private actor SnapshotConfigStore: TranslationConfigurationStoring {
    var config: TranslationServiceConfiguration = .default
    func load() async throws -> TranslationServiceConfiguration { config }
    func save(_ configuration: TranslationServiceConfiguration) async throws {
      config = configuration
    }
  }

  private actor SnapshotKeyStore: TranslationAPIKeyStoring {
    var keys: [UUID: String] = [:]
    func readKey(for serviceID: UUID) async throws -> String? { keys[serviceID] }
    func saveKey(_ key: String, for serviceID: UUID) async throws { keys[serviceID] = key }
    func removeKey(for serviceID: UUID) async throws { keys.removeValue(forKey: serviceID) }
    func hasKey(for serviceID: UUID) async -> Bool { keys[serviceID] != nil }
  }

  private struct SnapshotTester: CloudTranslationTesting {
    func testConfiguration(
      _ service: CloudTranslationService, apiKey: String?, targetLanguage: String
    ) async -> Result<RoostDomain.Translation, PostTranslationError> {
      .failure(.unavailable)
    }
  }

  @Test func emptySkipListDoesNotResolveSourceLanguage() async throws {
    let owner = AccountRef(id: AccountID(userID: "skip-reader"), sessionGeneration: 1)
    let post = PostRowModel(
      id: PostIdentity(postID: "p-skip"), owner: owner, revision: 1, author: nil,
      text: AttributedString("This is an English post with undetermined language tag."),
      createdAt: nil, counts: [:], media: [], quote: nil, repostedBy: nil, article: nil,
      available: true, translatable: true, language: "und")
    let quote = QuoteRowModel(
      id: PostIdentity(postID: "q-skip"), author: "Author",
      text: AttributedString("This is an English quoted post with undetermined language tag."),
      available: true, translatable: true, language: "und")
    let preferences = PreferencesModel(
      store: PreferenceStore(persistence: try await PersistenceActor.open(inMemory: true)))
    await preferences.loadDevice()
    preferences.set(.automaticTranslation, value: "on")
    preferences.set(.translationSkipLanguages, value: "")
    await preferences.flush()

    let model = PostTranslationModel()
    var postDetections = 0
    let postSnapshot = PostTranslationSnapshot.resolve(
      post: post, expanded: false, previewOnly: false, focalTranslation: nil,
      preferences: preferences, translationSettings: nil, translation: model,
      preferredLocalization: { "zh-Hans" },
      sourceLanguage: {
        postDetections += 1
        return post.resolvedSourceLanguage
      })
    #expect(postSnapshot.effectiveAutomatic)
    #expect(postDetections == 0)

    var quoteDetections = 0
    let quoteSnapshot = QuoteTranslationSnapshot.resolve(
      quote: quote, owner: owner, previewOnly: false, history: false,
      preferences: preferences, translationSettings: nil, translation: model,
      preferredLocalization: { "zh-Hans" },
      sourceLanguage: {
        quoteDetections += 1
        return quote.resolvedSourceLanguage
      })
    #expect(quoteSnapshot.effectiveAutomatic)
    #expect(quoteDetections == 0)

    // Once the skip list is non-empty, source language resolution runs and skips matching posts.
    preferences.set(.translationSkipLanguages, value: "en")
    await preferences.flush()
    let skippedPost = PostTranslationSnapshot.resolve(
      post: post, expanded: false, previewOnly: false, focalTranslation: nil,
      preferences: preferences, translationSettings: nil, translation: model,
      preferredLocalization: { "zh-Hans" },
      sourceLanguage: {
        postDetections += 1
        return post.resolvedSourceLanguage
      })
    #expect(!skippedPost.effectiveAutomatic)
    #expect(postDetections == 1)

    let skippedQuote = QuoteTranslationSnapshot.resolve(
      quote: quote, owner: owner, previewOnly: false, history: false,
      preferences: preferences, translationSettings: nil, translation: model,
      preferredLocalization: { "zh-Hans" },
      sourceLanguage: {
        quoteDetections += 1
        return quote.resolvedSourceLanguage
      })
    #expect(!skippedQuote.effectiveAutomatic)
    #expect(quoteDetections == 1)
  }

  @Test func rowModelCachesResolvedSourceLanguagePerRowValue() {
    let owner = AccountRef(id: AccountID(userID: "cache-reader"), sessionGeneration: 1)
    var post = PostRowModel(
      id: PostIdentity(postID: "p-cache"), owner: owner, revision: 1, author: nil,
      text: AttributedString("Bonjour tout le monde"), createdAt: nil, counts: [:], media: [],
      quote: nil, repostedBy: nil, article: nil, available: true, language: "und")
    var postCalls = 0
    let resolvePost: (String?, String?, String?) -> String? = { declared, embedded, text in
      postCalls += 1
      return TranslationLanguageDetector.resolveSourceLanguage(
        declared: declared, embeddedSource: embedded, text: text)
    }
    let firstPostLang = post.resolvedSourceLanguage(using: resolvePost)
    let secondPostLang = post.resolvedSourceLanguage(using: resolvePost)
    #expect(firstPostLang == "fr")
    #expect(secondPostLang == "fr")
    #expect(postCalls == 1)
    // Unrelated mutations preserve the cached source language.
    post.viewer = [.liked: true]
    #expect(post.resolvedSourceLanguage(using: resolvePost) == "fr")
    #expect(postCalls == 1)
    // Changing language invalidates the cached source language.
    post.language = "ja"
    #expect(post.resolvedSourceLanguage(using: resolvePost) == "ja")
    #expect(postCalls == 2)
    // Caching nil results also avoids repeated detection.
    let shortPost = PostRowModel(
      id: PostIdentity(postID: "p-nil"), owner: owner, revision: 1, author: nil,
      text: AttributedString("ok"), createdAt: nil, counts: [:], media: [], quote: nil,
      repostedBy: nil, article: nil, available: true, language: "und")
    var nilCalls = 0
    let resolveNil: (String?, String?, String?) -> String? = { declared, embedded, text in
      nilCalls += 1
      return TranslationLanguageDetector.resolveSourceLanguage(
        declared: declared, embeddedSource: embedded, text: text)
    }
    #expect(shortPost.resolvedSourceLanguage(using: resolveNil) == nil)
    #expect(shortPost.resolvedSourceLanguage(using: resolveNil) == nil)
    #expect(nilCalls == 1)

    // Equivalent caching behavior on QuoteRowModel.
    var quote = QuoteRowModel(
      id: PostIdentity(postID: "q-cache"), author: "Author",
      text: AttributedString("Bonjour tout le monde"), available: true, language: "und")
    var quoteCalls = 0
    let resolveQuote: (String?, String?, String?) -> String? = { declared, embedded, text in
      quoteCalls += 1
      return TranslationLanguageDetector.resolveSourceLanguage(
        declared: declared, embeddedSource: embedded, text: text)
    }
    #expect(quote.resolvedSourceLanguage(using: resolveQuote) == "fr")
    #expect(quote.resolvedSourceLanguage(using: resolveQuote) == "fr")
    #expect(quoteCalls == 1)
    quote.viewer = [.bookmarked: true]
    #expect(quote.resolvedSourceLanguage(using: resolveQuote) == "fr")
    #expect(quoteCalls == 1)
    quote.language = "de"
    #expect(quote.resolvedSourceLanguage(using: resolveQuote) == "de")
    #expect(quoteCalls == 2)
  }

  @Test func translationSnapshotsMatchAutomaticPreviewSkipAndCloudCombinations() async throws {
    let owner = AccountRef(id: AccountID(userID: "combo-reader"), sessionGeneration: 1)
    let post = PostRowModel(
      id: PostIdentity(postID: "p-combo"), owner: owner, revision: 1, author: nil,
      text: AttributedString("今日は晴れです。"), createdAt: nil, counts: [:], media: [], quote: nil,
      repostedBy: nil, article: nil, available: true, translatable: true,
      translation: PostTranslation(
        text: "X embedded", sourceLanguage: "ja", destinationLanguage: "zh"),
      language: "ja")
    let quote = QuoteRowModel(
      id: PostIdentity(postID: "q-combo"), author: "Author",
      text: AttributedString("Bonjour tout le monde."), available: true, translatable: true,
      translation: PostTranslation(
        text: "X quote embedded", sourceLanguage: "fr", destinationLanguage: "zh"),
      language: "fr")

    let preferences = PreferencesModel(
      store: PreferenceStore(persistence: try await PersistenceActor.open(inMemory: true)))
    await preferences.loadDevice()
    preferences.set(.translationTargetLanguage, value: "zh-Hans")

    let configStore = SnapshotConfigStore()
    let keyStore = SnapshotKeyStore()
    let settings = TranslationSettingsModel(
      configStore: configStore, keyStore: keyStore, tester: SnapshotTester(),
      clearCacheForProvider: { _ in })
    await settings.load()

    let postModel = PostTranslationModel()
    let quoteModel = PostTranslationModel()

    // 1. Preview off, automatic off -> non-expanded hides controls, expanded still shows controls.
    preferences.set(.automaticTranslation, value: "off")
    preferences.set(.previewTranslation, value: "off")
    await preferences.flush()
    let hiddenPreview = PostTranslationSnapshot.resolve(
      post: post, expanded: false, previewOnly: false, focalTranslation: nil,
      preferences: preferences, translationSettings: settings, translation: postModel,
      preferredLocalization: { "zh-Hans" })
    #expect(!hiddenPreview.effectiveAutomatic)
    #expect(!hiddenPreview.showsTranslation)
    #expect(!hiddenPreview.hasTranslationControls)
    #expect(hiddenPreview.request == nil)
    let expandedPreviewOff = PostTranslationSnapshot.resolve(
      post: post, expanded: true, previewOnly: false, focalTranslation: nil,
      preferences: preferences, translationSettings: settings, translation: postModel,
      preferredLocalization: { "zh-Hans" })
    #expect(expandedPreviewOff.showsTranslation)
    #expect(expandedPreviewOff.hasTranslationControls)
    #expect(expandedPreviewOff.request == nil)
    // askedInput still constructs the request for manual tap.
    let manualAsked = PostTranslationSnapshot.askedInput(
      post: post, expanded: true, previewOnly: false, focalTranslation: nil,
      preferences: preferences, translationSettings: settings,
      preferredLocalization: { "zh-Hans" })
    #expect(manualAsked.request?.target == "zh")
    #expect(manualAsked.request?.providerKey == RoostDomain.Translation.xProvider)
    #expect(manualAsked.request?.sourceText == nil)
    #expect(manualAsked.embedded == post.translation)

    // 2. Automatic on, skip ja -> post skips, quote (fr) still auto-translates on X.
    preferences.set(.automaticTranslation, value: "on")
    preferences.set(.previewTranslation, value: "on")
    preferences.set(.translationSkipLanguages, value: "ja")
    await preferences.flush()
    let skippedPost = PostTranslationSnapshot.resolve(
      post: post, expanded: false, previewOnly: false, focalTranslation: nil,
      preferences: preferences, translationSettings: settings, translation: postModel,
      preferredLocalization: { "zh-Hans" })
    #expect(!skippedPost.effectiveAutomatic)
    #expect(skippedPost.showsTranslation)
    #expect(skippedPost.hasTranslationControls)
    #expect(skippedPost.request == nil)

    let autoQuote = QuoteTranslationSnapshot.resolve(
      quote: quote, owner: owner, previewOnly: false, history: false,
      preferences: preferences, translationSettings: settings, translation: quoteModel,
      preferredLocalization: { "zh-Hans" })
    #expect(autoQuote.effectiveAutomatic)
    #expect(autoQuote.request?.target == "zh")
    #expect(autoQuote.request?.providerKey == RoostDomain.Translation.xProvider)
    #expect(autoQuote.input.embedded == quote.translation)

    // 3. Cloud service saved + authorized -> full BCP-47 target, sourceText populated, embedded nil.
    preferences.set(.translationSkipLanguages, value: "")
    preferences.set(.translationDisplayMode, value: TranslationDisplayMode.bilingual.rawValue)
    await preferences.flush()
    let service = CloudTranslationService(
      name: "My OpenAI", kind: .openAICompatible, baseURL: "https://api.openai.com/v1",
      model: "gpt-4o-mini")
    #expect(await settings.saveService(service, apiKey: "sk-test"))
    #expect(await settings.authorizeService(service.id, select: true))
    let cloudPost = PostTranslationSnapshot.resolve(
      post: post, expanded: false, previewOnly: false, focalTranslation: nil,
      preferences: preferences, translationSettings: settings, translation: postModel,
      preferredLocalization: { "zh-Hans" })
    #expect(cloudPost.isUsingCloudTranslation)
    #expect(cloudPost.effectiveAutomatic)
    #expect(cloudPost.request?.target == "zh-Hans")
    #expect(cloudPost.request?.providerKey == service.providerKey)
    #expect(cloudPost.request?.sourceText == "今日は晴れです。")
    #expect(cloudPost.input.embedded == nil)

    // Translate post and verify bilingual mode keeps original in shownBody and translation in bilingualTranslatedBody.
    let translator = Translator()
    postModel.update(cloudPost.input)
    postModel.startAutomatically()
    await postModel.run(using: translator)
    let bilingualPost = PostTranslationSnapshot.resolve(
      post: post, expanded: false, previewOnly: false, focalTranslation: nil,
      preferences: preferences, translationSettings: settings, translation: postModel,
      preferredLocalization: { "zh-Hans" })
    #expect(bilingualPost.shownTranslation?.text == "译文")
    #expect(bilingualPost.shownBody == post.readingBody)
    #expect(bilingualPost.bilingualTranslatedBody.map { String($0.text.characters) } == "译文")

    // Switching display mode to .translation replaces shownBody and clears bilingualTranslatedBody.
    preferences.set(.translationDisplayMode, value: TranslationDisplayMode.translation.rawValue)
    await preferences.flush()
    let replacedPost = PostTranslationSnapshot.resolve(
      post: post, expanded: false, previewOnly: false, focalTranslation: nil,
      preferences: preferences, translationSettings: settings, translation: postModel,
      preferredLocalization: { "zh-Hans" })
    #expect(replacedPost.shownBody.map { String($0.text.characters) } == "译文")
    #expect(replacedPost.bilingualTranslatedBody == nil)
  }

  @Test func renderedTranslationBodyReusesCacheAndInvalidatesOnOriginalTranslationOrModeChange()
    async throws
  {
    actor VersionedTranslator: PostTranslating {
      var version = 0
      func translate(_ request: PostTranslationRequest) async throws(PostTranslationError)
        -> RoostDomain.Translation
      {
        try await translate(request, forceRefresh: false)
      }
      func translate(
        _ request: PostTranslationRequest, forceRefresh: Bool
      ) async throws(PostTranslationError) -> RoostDomain.Translation {
        version += 1
        return RoostDomain.Translation(
          sourceRevision: request.textRevision,
          text: "Translated v\(version) https://t.co/ok",
          detectedSource: "ja",
          provider: "cloud:svc-1",
          providerDisplayName: "Cloud")
      }
    }

    let owner = AccountRef(id: AccountID(userID: "render-cache-reader"), sessionGeneration: 1)
    let rawOriginal = "Check https://t.co/ok"
    let rev = RoostDomain.Translation.revision(of: rawOriginal)
    let docWithoutEntities = TextDocument(
      rawText: rawOriginal, textRevision: rev, indexUnit: .utf16, entities: [])
    let docWithVerifiedURL = TextDocument(
      rawText: rawOriginal, textRevision: rev, indexUnit: .utf16,
      entities: [
        TextEntity(
          range: TextOffsets(6, 19), kind: .url, textRevision: rev,
          rawURL: "https://t.co/ok", expandedURL: "https://example.test/ok",
          display: "example.test/ok")
      ])

    var post = PostRowModel(
      id: PostIdentity(postID: "p-render"), owner: owner, revision: 1, author: nil,
      text: AttributedString(rawOriginal), createdAt: nil, counts: [:], media: [], quote: nil,
      repostedBy: nil, article: nil, available: true, translatable: true,
      textDocument: docWithoutEntities)

    let preferences = PreferencesModel(
      store: PreferenceStore(persistence: try await PersistenceActor.open(inMemory: true)))
    await preferences.loadDevice()
    preferences.set(.automaticTranslation, value: "on")
    preferences.set(.translationDisplayMode, value: TranslationDisplayMode.translation.rawValue)
    await preferences.flush()

    let translator = VersionedTranslator()
    let model = PostTranslationModel()
    let initial = PostTranslationSnapshot.resolve(
      post: post, expanded: false, previewOnly: false, focalTranslation: nil,
      preferences: preferences, translationSettings: nil, translation: model,
      preferredLocalization: { "zh-Hans" })
    model.update(initial.input)
    model.startAutomatically()
    await model.run(using: translator)

    var renderCalls = 0
    let countingRender: (RoostDomain.Translation, TextDocument?) -> AttributedString = {
      renderCalls += 1
      return $0.rendered(original: $1)
    }

    // Repeated reads of the same translation and original document render only once.
    let first = PostTranslationSnapshot.resolve(
      post: post, expanded: false, previewOnly: false, focalTranslation: nil,
      preferences: preferences, translationSettings: nil, translation: model,
      preferredLocalization: { "zh-Hans" }, renderTranslation: countingRender)
    let second = PostTranslationSnapshot.resolve(
      post: post, expanded: false, previewOnly: false, focalTranslation: nil,
      preferences: preferences, translationSettings: nil, translation: model,
      preferredLocalization: { "zh-Hans" }, renderTranslation: countingRender)
    #expect(renderCalls == 1)
    #expect(first.shownBody == second.shownBody)
    #expect(
      first.shownBody?.text.runs.compactMap(\.link).map(\.absoluteString)
        == ["https://t.co/ok"])

    // Display mode change updates shownBody/bilingualTranslatedBody without re-rendering text.
    preferences.set(.translationDisplayMode, value: TranslationDisplayMode.bilingual.rawValue)
    await preferences.flush()
    let bilingual = PostTranslationSnapshot.resolve(
      post: post, expanded: false, previewOnly: false, focalTranslation: nil,
      preferences: preferences, translationSettings: nil, translation: model,
      preferredLocalization: { "zh-Hans" }, renderTranslation: countingRender)
    #expect(renderCalls == 1)
    #expect(bilingual.shownBody == post.readingBody)
    #expect(bilingual.bilingualTranslatedBody == first.shownBody)

    // Updating original textDocument invalidates the rendered translation cache and re-renders.
    preferences.set(.translationDisplayMode, value: TranslationDisplayMode.translation.rawValue)
    await preferences.flush()
    post.textDocument = docWithVerifiedURL
    let withVerifiedLink = PostTranslationSnapshot.resolve(
      post: post, expanded: false, previewOnly: false, focalTranslation: nil,
      preferences: preferences, translationSettings: nil, translation: model,
      preferredLocalization: { "zh-Hans" }, renderTranslation: countingRender)
    let withVerifiedLinkAgain = PostTranslationSnapshot.resolve(
      post: post, expanded: false, previewOnly: false, focalTranslation: nil,
      preferences: preferences, translationSettings: nil, translation: model,
      preferredLocalization: { "zh-Hans" }, renderTranslation: countingRender)
    #expect(renderCalls == 2)
    #expect(withVerifiedLink.shownBody == withVerifiedLinkAgain.shownBody)
    #expect(
      withVerifiedLink.shownBody?.text.runs.compactMap(\.link).map(\.absoluteString)
        .contains("https://example.test/ok") == true)

    // Retranslation produces a new translation result and invalidates the cache.
    model.retranslate(initial.input)
    await model.run(using: translator)
    let retranslated = PostTranslationSnapshot.resolve(
      post: post, expanded: false, previewOnly: false, focalTranslation: nil,
      preferences: preferences, translationSettings: nil, translation: model,
      preferredLocalization: { "zh-Hans" }, renderTranslation: countingRender)
    #expect(renderCalls == 3)
    #expect(
      retranslated.shownBody.map { String($0.text.characters) }?.contains("Translated v2") == true)

    // Quote card uses the same rendered translation cache.
    var quote = QuoteRowModel(
      id: PostIdentity(postID: "q-render"), author: "Author",
      text: AttributedString(rawOriginal), available: true, translatable: true,
      textDocument: docWithoutEntities)
    let quoteModel = PostTranslationModel()
    let quoteInit = QuoteTranslationSnapshot.resolve(
      quote: quote, owner: owner, previewOnly: false, history: false,
      preferences: preferences, translationSettings: nil, translation: quoteModel,
      preferredLocalization: { "zh-Hans" })
    quoteModel.update(quoteInit.input)
    quoteModel.startAutomatically()
    await quoteModel.run(using: translator)

    var quoteRenderCalls = 0
    let countingQuoteRender: (RoostDomain.Translation, TextDocument?) -> AttributedString = {
      quoteRenderCalls += 1
      return $0.rendered(original: $1)
    }
    let quoteFirst = QuoteTranslationSnapshot.resolve(
      quote: quote, owner: owner, previewOnly: false, history: false,
      preferences: preferences, translationSettings: nil, translation: quoteModel,
      preferredLocalization: { "zh-Hans" }, renderTranslation: countingQuoteRender)
    let quoteSecond = QuoteTranslationSnapshot.resolve(
      quote: quote, owner: owner, previewOnly: false, history: false,
      preferences: preferences, translationSettings: nil, translation: quoteModel,
      preferredLocalization: { "zh-Hans" }, renderTranslation: countingQuoteRender)
    #expect(quoteRenderCalls == 1)
    #expect(quoteFirst.displayedBody == quoteSecond.displayedBody)

    quote.textDocument = docWithVerifiedURL
    let quoteUpdated = QuoteTranslationSnapshot.resolve(
      quote: quote, owner: owner, previewOnly: false, history: false,
      preferences: preferences, translationSettings: nil, translation: quoteModel,
      preferredLocalization: { "zh-Hans" }, renderTranslation: countingQuoteRender)
    #expect(quoteRenderCalls == 2)
    #expect(
      quoteUpdated.displayedBody?.text.runs.compactMap(\.link).map(\.absoluteString)
        .contains("https://example.test/ok") == true)
  }

  @Test func unknownLanguageResolveAndAskedInputStayOffMainAndRespectGates() async throws {
    let owner = AccountRef(id: AccountID(userID: "deferred-lang-reader"), sessionGeneration: 1)
    let longEnglish = String(
      repeating: "This is an English paragraph for deferred language detection. ", count: 160)
    let unknownPost = PostRowModel(
      id: PostIdentity(postID: "p-und-long"), owner: owner, revision: 1, author: nil,
      text: AttributedString(longEnglish), createdAt: nil, counts: [:], media: [], quote: nil,
      repostedBy: nil, article: nil, available: true, translatable: true, language: "und")
    let unknownQuote = QuoteRowModel(
      id: PostIdentity(postID: "q-und-long"), author: "Author",
      text: AttributedString(longEnglish), available: true, translatable: true, language: "und")

    let preferences = PreferencesModel(
      store: PreferenceStore(persistence: try await PersistenceActor.open(inMemory: true)))
    await preferences.loadDevice()
    preferences.set(.automaticTranslation, value: "on")
    preferences.set(.previewTranslation, value: "off")
    preferences.set(.translationSkipLanguages, value: "en,zh")
    await preferences.flush()

    let postModel = PostTranslationModel()
    let quoteModel = PostTranslationModel()

    // 1. Unknown language with non-empty skip list never runs synchronous detection in resolve or
    // askedInput; previewTranslation=off hides controls until detection clears.
    let pendingPost = PostTranslationSnapshot.resolve(
      post: unknownPost, expanded: false, previewOnly: false, focalTranslation: nil,
      preferences: preferences, translationSettings: nil, translation: postModel,
      preferredLocalization: { "zh-Hans" })
    #expect(!pendingPost.effectiveAutomatic)
    #expect(!pendingPost.showsTranslation)
    #expect(!pendingPost.hasTranslationControls)
    #expect(pendingPost.request == nil)
    #expect(pendingPost.input.pendingLanguageCheck != nil)
    #expect(unknownPost.knownOrCachedSourceLanguage == .pending)

    let pendingQuote = QuoteTranslationSnapshot.resolve(
      quote: unknownQuote, owner: owner, previewOnly: false, history: false,
      preferences: preferences, translationSettings: nil, translation: quoteModel,
      preferredLocalization: { "zh-Hans" })
    #expect(!pendingQuote.effectiveAutomatic)
    #expect(!pendingQuote.showsTranslation)
    #expect(!pendingQuote.hasTranslationControls)
    #expect(pendingQuote.request == nil)
    #expect(pendingQuote.input.pendingLanguageCheck != nil)
    #expect(unknownQuote.knownOrCachedSourceLanguage == .pending)

    // Expanded or previewTranslation=on keeps manual controls usable without running detection.
    let expandedPending = PostTranslationSnapshot.resolve(
      post: unknownPost, expanded: true, previewOnly: false, focalTranslation: nil,
      preferences: preferences, translationSettings: nil, translation: postModel,
      preferredLocalization: { "zh-Hans" })
    #expect(!expandedPending.effectiveAutomatic)
    #expect(expandedPending.showsTranslation)
    #expect(expandedPending.hasTranslationControls)
    #expect(expandedPending.input.pendingLanguageCheck != nil)

    let manualPostInput = PostTranslationSnapshot.askedInput(
      post: unknownPost, expanded: true, previewOnly: false, focalTranslation: nil,
      preferences: preferences, translationSettings: nil, translation: postModel,
      preferredLocalization: { "zh-Hans" })
    let manualQuoteInput = QuoteTranslationSnapshot.askedInput(
      quote: unknownQuote, owner: owner, previewOnly: false, history: false,
      preferences: preferences, translationSettings: nil, translation: quoteModel,
      preferredLocalization: { "zh-Hans" })
    #expect(manualPostInput.request != nil && manualPostInput.pendingLanguageCheck == nil)
    #expect(manualQuoteInput.request != nil && manualQuoteInput.pendingLanguageCheck == nil)
    #expect(unknownPost.knownOrCachedSourceLanguage == .pending)
    #expect(unknownQuote.knownOrCachedSourceLanguage == .pending)

    // 2. Declared and embedded languages resolve synchronously without pending detection.
    var declaredEnglish = unknownPost
    declaredEnglish.language = "en"
    let declaredSkipped = PostTranslationSnapshot.resolve(
      post: declaredEnglish, expanded: false, previewOnly: false, focalTranslation: nil,
      preferences: preferences, translationSettings: nil, translation: PostTranslationModel(),
      preferredLocalization: { "zh-Hans" })
    #expect(!declaredSkipped.effectiveAutomatic)
    #expect(declaredSkipped.input.pendingLanguageCheck == nil)

    var embeddedJapanese = unknownPost
    embeddedJapanese.translation = PostTranslation(
      text: "Embedded", sourceLanguage: "ja", destinationLanguage: "zh")
    let embeddedAllowed = PostTranslationSnapshot.resolve(
      post: embeddedJapanese, expanded: false, previewOnly: false, focalTranslation: nil,
      preferences: preferences, translationSettings: nil, translation: PostTranslationModel(),
      preferredLocalization: { "zh-Hans" })
    #expect(embeddedAllowed.effectiveAutomatic)
    #expect(embeddedAllowed.input.pendingLanguageCheck == nil)

    // 3. previewOnly, ineligible, history, displayMode=.original, scene toggles, and unauthorized
    // cloud services all suppress pending background detection.
    let previewPost = PostTranslationSnapshot.resolve(
      post: unknownPost, expanded: false, previewOnly: true, focalTranslation: nil,
      preferences: preferences, translationSettings: nil, translation: PostTranslationModel(),
      preferredLocalization: { "zh-Hans" })
    #expect(previewPost.input.pendingLanguageCheck == nil)

    var untranslatablePost = unknownPost
    untranslatablePost.translatable = false
    let ineligiblePost = PostTranslationSnapshot.resolve(
      post: untranslatablePost, expanded: false, previewOnly: false, focalTranslation: nil,
      preferences: preferences, translationSettings: nil, translation: PostTranslationModel(),
      preferredLocalization: { "zh-Hans" })
    #expect(ineligiblePost.input.pendingLanguageCheck == nil)

    let historyQuote = QuoteTranslationSnapshot.resolve(
      quote: unknownQuote, owner: owner, previewOnly: false, history: true,
      preferences: preferences, translationSettings: nil, translation: PostTranslationModel(),
      preferredLocalization: { "zh-Hans" })
    #expect(historyQuote.input.pendingLanguageCheck == nil)

    preferences.set(.translationDisplayMode, value: TranslationDisplayMode.original.rawValue)
    await preferences.flush()
    let originalMode = PostTranslationSnapshot.resolve(
      post: unknownPost, expanded: false, previewOnly: false, focalTranslation: nil,
      preferences: preferences, translationSettings: nil, translation: PostTranslationModel(),
      preferredLocalization: { "zh-Hans" })
    #expect(originalMode.input.pendingLanguageCheck == nil)

    preferences.set(.translationDisplayMode, value: TranslationDisplayMode.translation.rawValue)
    preferences.set(.autoTranslateTimelinePosts, value: "off")
    preferences.set(.autoTranslateQuotes, value: "off")
    await preferences.flush()
    let timelineSceneOff = PostTranslationSnapshot.resolve(
      post: unknownPost, expanded: false, previewOnly: false, focalTranslation: nil,
      preferences: preferences, translationSettings: nil, translation: PostTranslationModel(),
      preferredLocalization: { "zh-Hans" })
    let quoteSceneOff = QuoteTranslationSnapshot.resolve(
      quote: unknownQuote, owner: owner, previewOnly: false, history: false,
      preferences: preferences, translationSettings: nil, translation: PostTranslationModel(),
      preferredLocalization: { "zh-Hans" })
    #expect(timelineSceneOff.input.pendingLanguageCheck == nil)
    #expect(quoteSceneOff.input.pendingLanguageCheck == nil)

    preferences.set(.autoTranslateTimelinePosts, value: "on")
    preferences.set(.autoTranslateQuotes, value: "on")
    await preferences.flush()

    // Cloud service saved with API key, selected, but NOT authorized yet -> zero pending check.
    let configStore = SnapshotConfigStore()
    let keyStore = SnapshotKeyStore()
    let settings = TranslationSettingsModel(
      configStore: configStore, keyStore: keyStore, tester: SnapshotTester(),
      clearCacheForProvider: { _ in })
    await settings.load()
    let service = CloudTranslationService(
      name: "Cloud", kind: .openAICompatible, baseURL: "https://api.openai.com/v1",
      model: "gpt-4o-mini")
    #expect(await settings.saveService(service, apiKey: "sk-test"))
    #expect(await settings.select(.cloud(service.id)))
    #expect(!settings.isActiveCloudServiceReadyForAuto)
    let unauthorizedCloud = PostTranslationSnapshot.resolve(
      post: unknownPost, expanded: false, previewOnly: false, focalTranslation: nil,
      preferences: preferences, translationSettings: settings, translation: PostTranslationModel(),
      preferredLocalization: { "zh-Hans" })
    #expect(!unauthorizedCloud.effectiveAutomatic)
    #expect(unauthorizedCloud.request == nil)
    #expect(unauthorizedCloud.input.pendingLanguageCheck == nil)

    // Authorizing enables pending detection while still withholding request/sourceText until done.
    #expect(await settings.authorizeService(service.id, select: true))
    let authorizedCloud = PostTranslationSnapshot.resolve(
      post: unknownPost, expanded: false, previewOnly: false, focalTranslation: nil,
      preferences: preferences, translationSettings: settings, translation: PostTranslationModel(),
      preferredLocalization: { "zh-Hans" })
    #expect(!authorizedCloud.effectiveAutomatic)
    #expect(authorizedCloud.request == nil)
    #expect(authorizedCloud.input.pendingLanguageCheck != nil)
  }

  @Test(.timeLimit(.minutes(1)))
  func backgroundDetectionRunsOffMainCachesResultsAndGatesAutomaticRequests() async throws {
    let owner = AccountRef(id: AccountID(userID: "bg-detect-reader"), sessionGeneration: 1)
    let englishPost = PostRowModel(
      id: PostIdentity(postID: "p-bg-en"), owner: owner, revision: 1, author: nil,
      text: AttributedString("This is an English post that must be skipped automatically."),
      createdAt: nil, counts: [:], media: [], quote: nil, repostedBy: nil, article: nil,
      available: true, translatable: true, language: "und")
    let japanesePost = PostRowModel(
      id: PostIdentity(postID: "p-bg-ja"), owner: owner, revision: 1, author: nil,
      text: AttributedString("今日は新しい本を読んで静かな公園を散歩しました。"),
      createdAt: nil, counts: [:], media: [], quote: nil, repostedBy: nil, article: nil,
      available: true, translatable: true, language: "und")
    let shortPost = PostRowModel(
      id: PostIdentity(postID: "p-bg-nil"), owner: owner, revision: 1, author: nil,
      text: AttributedString("ok"), createdAt: nil, counts: [:], media: [], quote: nil,
      repostedBy: nil, article: nil, available: true, translatable: true, language: "und")
    let japaneseQuote = QuoteRowModel(
      id: PostIdentity(postID: "q-bg-ja"), author: "Author",
      text: AttributedString("今日は新しい本を読んで静かな公園を散歩しました。"),
      available: true, translatable: true, language: "und")

    let preferences = PreferencesModel(
      store: PreferenceStore(persistence: try await PersistenceActor.open(inMemory: true)))
    await preferences.loadDevice()
    preferences.set(.automaticTranslation, value: "on")
    preferences.set(.previewTranslation, value: "off")
    preferences.set(.translationSkipLanguages, value: "en,zh")
    await preferences.flush()

    let configStore = SnapshotConfigStore()
    let keyStore = SnapshotKeyStore()
    let settings = TranslationSettingsModel(
      configStore: configStore, keyStore: keyStore, tester: SnapshotTester(),
      clearCacheForProvider: { _ in })
    await settings.load()
    let service = CloudTranslationService(
      name: "Cloud", kind: .openAICompatible, baseURL: "https://api.openai.com/v1",
      model: "gpt-4o-mini")
    #expect(await settings.saveService(service, apiKey: "sk-test"))
    #expect(await settings.authorizeService(service.id, select: true))

    // 1. Skipped English post: off-main detection, zero network leak, zero redraw, cached across
    // offscreen/onscreen, and manual translation remains available.
    let translator = Translator()
    let enModel = PostTranslationModel()
    let enProbe = DetectionProbe()
    let enRedraws = Redraws()
    let enSnap1 = withObservationTracking {
      PostTranslationSnapshot.resolve(
        post: englishPost, expanded: false, previewOnly: false, focalTranslation: nil,
        preferences: preferences, translationSettings: settings, translation: enModel,
        preferredLocalization: { "zh-Hans" })
    } onChange: {
      enRedraws.count.withLock { $0 += 1 }
    }
    #expect(enSnap1.request == nil && enSnap1.input.pendingLanguageCheck != nil)

    // While pending, automatic translation cannot send any request.
    enModel.update(enSnap1.input)
    enModel.startAutomatically()
    await enModel.run(using: translator)
    #expect(await translator.requests.isEmpty)

    await enModel.runAutomaticLifecycle(
      for: enSnap1.input,
      wait: { enProbe.waitCalls.withLock { $0 += 1 } },
      detect: { token in
        enProbe.detectCalls.withLock { $0 += 1 }
        return await TranslationLanguageDetector.detectOffMain(for: token) { raw in
          enProbe.ranOnMain.withLock { $0.append(Self.currentThreadIsMain()) }
          return TranslationLanguageDetector.detect(in: raw)
        }
      })
    #expect(enProbe.ranOnMain.withLock { $0 } == [false])
    #expect(enProbe.waitCalls.withLock { $0 } == 1)
    #expect(enProbe.detectCalls.withLock { $0 } == 1)
    #expect(englishPost.knownOrCachedSourceLanguage == .resolved("en"))
    #expect(enRedraws.count.withLock { $0 } == 0)
    #expect(enModel.state == .idle && enModel.attempt == nil)
    #expect(await translator.requests.isEmpty)

    // Scrolling offscreen and back onscreen does not re-sleep or re-detect the skipped row.
    let enInactive = PostTranslationInput(
      request: enSnap1.input.request, embedded: enSnap1.input.embedded,
      automatic: enSnap1.input.automatic, eligible: enSnap1.input.eligible, active: false,
      pendingLanguageCheck: enSnap1.input.pendingLanguageCheck)
    enModel.update(enInactive)
    await enModel.runAutomaticLifecycle(
      for: enSnap1.input,
      wait: { enProbe.waitCalls.withLock { $0 += 1 } },
      detect: { token in
        enProbe.detectCalls.withLock { $0 += 1 }
        return await TranslationLanguageDetector.detectOffMain(for: token)
      })
    #expect(enProbe.waitCalls.withLock { $0 } == 1)
    #expect(enProbe.detectCalls.withLock { $0 } == 1)

    // Manual toggle, retry, and retranslate remain available on the skipped post.
    let manualInput = PostTranslationSnapshot.askedInput(
      post: englishPost, expanded: true, previewOnly: false, focalTranslation: nil,
      preferences: preferences, translationSettings: settings, translation: enModel,
      preferredLocalization: { "zh-Hans" })
    enModel.toggle(manualInput)
    await enModel.run(using: translator)
    #expect(enModel.state.visibleTranslation(for: manualInput.request?.textRevision) != nil)
    #expect(await translator.requests.count == 1)
    enModel.retranslate(manualInput)
    await enModel.run(using: translator)
    #expect(await translator.requests.count == 2)

    // Removing "en" from skip list reuses the cached "en" result synchronously without re-detecting.
    preferences.set(.translationSkipLanguages, value: "zh")
    await preferences.flush()
    let enUnblocked = PostTranslationSnapshot.resolve(
      post: englishPost, expanded: false, previewOnly: false, focalTranslation: nil,
      preferences: preferences, translationSettings: settings, translation: PostTranslationModel(),
      preferredLocalization: { "zh-Hans" })
    #expect(enUnblocked.effectiveAutomatic && enUnblocked.input.pendingLanguageCheck == nil)

    // 2. Non-skipped Japanese post with previewTranslation=off: invalidates view once and consumes
    // dwell credit without sleeping a second 300ms.
    preferences.set(.translationSkipLanguages, value: "en,zh")
    await preferences.flush()
    let jaModel = PostTranslationModel()
    let jaProbe = DetectionProbe()
    let jaRedraws = Redraws()
    let jaSnap1 = withObservationTracking {
      PostTranslationSnapshot.resolve(
        post: japanesePost, expanded: false, previewOnly: false, focalTranslation: nil,
        preferences: preferences, translationSettings: nil, translation: jaModel,
        preferredLocalization: { "zh-Hans" })
    } onChange: {
      jaRedraws.count.withLock { $0 += 1 }
    }
    #expect(!jaSnap1.showsTranslation && jaSnap1.request == nil)

    await jaModel.runAutomaticLifecycle(
      for: jaSnap1.input,
      wait: { jaProbe.waitCalls.withLock { $0 += 1 } },
      detect: { token in
        jaProbe.detectCalls.withLock { $0 += 1 }
        return await TranslationLanguageDetector.detectOffMain(for: token) { raw in
          jaProbe.ranOnMain.withLock { $0.append(Self.currentThreadIsMain()) }
          return TranslationLanguageDetector.detect(in: raw)
        }
      })
    #expect(jaProbe.ranOnMain.withLock { $0 } == [false])
    #expect(jaRedraws.count.withLock { $0 } == 1)
    #expect(japanesePost.knownOrCachedSourceLanguage == .resolved("ja"))

    let jaSnap2 = PostTranslationSnapshot.resolve(
      post: japanesePost, expanded: false, previewOnly: false, focalTranslation: nil,
      preferences: preferences, translationSettings: nil, translation: jaModel,
      preferredLocalization: { "zh-Hans" })
    #expect(jaSnap2.effectiveAutomatic && jaSnap2.showsTranslation && jaSnap2.request != nil)
    #expect(jaSnap2.input.pendingLanguageCheck == nil)

    await jaModel.runAutomaticLifecycle(
      for: jaSnap2.input,
      wait: { jaProbe.waitCalls.withLock { $0 += 1 } })
    await jaModel.run(using: translator)
    #expect(jaProbe.waitCalls.withLock { $0 } == 1)
    #expect(jaModel.state.visibleTranslation(for: jaSnap2.request?.textRevision)?.text == "译文")

    // 3. Undetermined nil detection caches .resolved(nil) and proceeds without re-detecting.
    let nilModel = PostTranslationModel()
    let nilProbe = DetectionProbe()
    let nilSnap1 = PostTranslationSnapshot.resolve(
      post: shortPost, expanded: false, previewOnly: false, focalTranslation: nil,
      preferences: preferences, translationSettings: nil, translation: nilModel,
      preferredLocalization: { "zh-Hans" })
    await nilModel.runAutomaticLifecycle(
      for: nilSnap1.input,
      wait: { nilProbe.waitCalls.withLock { $0 += 1 } },
      detect: { token in
        nilProbe.detectCalls.withLock { $0 += 1 }
        return await TranslationLanguageDetector.detectOffMain(for: token)
      })
    #expect(shortPost.knownOrCachedSourceLanguage == .resolved(nil))
    let nilSnap2 = PostTranslationSnapshot.resolve(
      post: shortPost, expanded: false, previewOnly: false, focalTranslation: nil,
      preferences: preferences, translationSettings: nil, translation: nilModel,
      preferredLocalization: { "zh-Hans" })
    #expect(nilSnap2.effectiveAutomatic && nilSnap2.input.pendingLanguageCheck == nil)
    #expect(nilProbe.detectCalls.withLock { $0 } == 1)

    // 4. Quote card follows the same off-main detection and single-dwell translation path.
    let quoteModel = PostTranslationModel()
    let quoteProbe = DetectionProbe()
    let quoteSnap1 = QuoteTranslationSnapshot.resolve(
      quote: japaneseQuote, owner: owner, previewOnly: false, history: false,
      preferences: preferences, translationSettings: nil, translation: quoteModel,
      preferredLocalization: { "zh-Hans" })
    #expect(quoteSnap1.input.pendingLanguageCheck != nil && quoteSnap1.request == nil)
    await quoteModel.runAutomaticLifecycle(
      for: quoteSnap1.input,
      wait: { quoteProbe.waitCalls.withLock { $0 += 1 } },
      detect: { token in
        await TranslationLanguageDetector.detectOffMain(for: token) { raw in
          quoteProbe.ranOnMain.withLock { $0.append(Self.currentThreadIsMain()) }
          return TranslationLanguageDetector.detect(in: raw)
        }
      })
    #expect(quoteProbe.ranOnMain.withLock { $0 } == [false])
    #expect(japaneseQuote.knownOrCachedSourceLanguage == .resolved("ja"))
    let quoteSnap2 = QuoteTranslationSnapshot.resolve(
      quote: japaneseQuote, owner: owner, previewOnly: false, history: false,
      preferences: preferences, translationSettings: nil, translation: quoteModel,
      preferredLocalization: { "zh-Hans" })
    #expect(quoteSnap2.effectiveAutomatic && quoteSnap2.request != nil)
    await quoteModel.runAutomaticLifecycle(
      for: quoteSnap2.input,
      wait: { quoteProbe.waitCalls.withLock { $0 += 1 } })
    await quoteModel.run(using: translator)
    #expect(quoteProbe.waitCalls.withLock { $0 } == 1)
    #expect(quoteModel.state.visibleTranslation(for: quoteSnap2.request?.textRevision) != nil)
  }

  @Test(.timeLimit(.minutes(1)))
  func backgroundDetectionGuardsAgainstCancellationOffscreenTextSessionAndSettingsChanges()
    async throws
  {
    let owner1 = AccountRef(id: AccountID(userID: "guard-reader"), sessionGeneration: 1)
    let owner2 = AccountRef(id: owner1.id, sessionGeneration: 2)
    let postID = PostIdentity(postID: "p-guard")
    let preferences = PreferencesModel(
      store: PreferenceStore(persistence: try await PersistenceActor.open(inMemory: true)))
    await preferences.loadDevice()
    preferences.set(.automaticTranslation, value: "on")
    preferences.set(.translationSkipLanguages, value: "en")
    await preferences.flush()

    // 1. Cancelled task never poisons the row cache or triggers a redraw.
    let cancelPost = PostRowModel(
      id: postID, owner: owner1, revision: 1, author: nil,
      text: AttributedString("This English post is cancelled mid-detection."),
      createdAt: nil, counts: [:], media: [], quote: nil, repostedBy: nil, article: nil,
      available: true, translatable: true, language: "und")
    let cancelModel = PostTranslationModel()
    let cancelRedraws = Redraws()
    let cancelSnap = withObservationTracking {
      PostTranslationSnapshot.resolve(
        post: cancelPost, expanded: false, previewOnly: false, focalTranslation: nil,
        preferences: preferences, translationSettings: nil, translation: cancelModel,
        preferredLocalization: { "zh-Hans" })
    } onChange: {
      cancelRedraws.count.withLock { $0 += 1 }
    }
    let cancelStarted = TestEvents<Void>()
    let cancelRelease = TestSuspension()
    let cancelTask = Task {
      await cancelModel.runAutomaticLifecycle(
        for: cancelSnap.input,
        wait: {},
        detect: { token in
          cancelStarted.send(())
          try? await cancelRelease.wait()
          return await TranslationLanguageDetector.detectOffMain(for: token)
        })
    }
    try await cancelStarted.next()
    cancelTask.cancel()
    cancelRelease.release()
    await cancelTask.value
    #expect(cancelPost.knownOrCachedSourceLanguage == .pending)
    #expect(cancelRedraws.count.withLock { $0 } == 0)

    // 2. Same row with replaced text (MODEL-07): stale Japanese detection cannot unlock an
    // updated English body, and stale dwell cannot shorten the new text's debounce.
    let textA = PostRowModel(
      id: postID, owner: owner1, revision: 1, author: nil,
      text: AttributedString("今日は新しい本を読んで静かな公園を散歩しました。"),
      createdAt: nil, counts: [:], media: [], quote: nil, repostedBy: nil, article: nil,
      available: true, translatable: true, language: "und")
    let textB = PostRowModel(
      id: postID, owner: owner1, revision: 2, author: nil,
      text: AttributedString("Updated English text for the exact same post identity."),
      createdAt: nil, counts: [:], media: [], quote: nil, repostedBy: nil, article: nil,
      available: true, translatable: true, language: "und")
    let replaceModel = PostTranslationModel()
    let replaceRedraws = Redraws()
    let snapA = withObservationTracking {
      PostTranslationSnapshot.resolve(
        post: textA, expanded: false, previewOnly: false, focalTranslation: nil,
        preferences: preferences, translationSettings: nil, translation: replaceModel,
        preferredLocalization: { "zh-Hans" })
    } onChange: {
      replaceRedraws.count.withLock { $0 += 1 }
    }
    let replaceStarted = TestEvents<Void>()
    let replaceRelease = TestSuspension()
    let replaceTask = Task {
      await replaceModel.runAutomaticLifecycle(
        for: snapA.input,
        wait: {},
        detect: { token in
          replaceStarted.send(())
          try? await replaceRelease.wait()
          return PostTranslationLanguageDetectionResult(
            language: "ja",
            textRevision: RoostDomain.Translation.revision(of: String(token.text.characters)))
        })
    }
    try await replaceStarted.next()

    let snapB = PostTranslationSnapshot.resolve(
      post: textB, expanded: false, previewOnly: false, focalTranslation: nil,
      preferences: preferences, translationSettings: nil, translation: replaceModel,
      preferredLocalization: { "zh-Hans" })
    replaceModel.update(snapB.input)
    replaceRelease.release()
    await replaceTask.value
    #expect(textB.knownOrCachedSourceLanguage == .pending)
    #expect(replaceRedraws.count.withLock { $0 } == 0)

    // Resolving textB detects "en" and skips it without sending any request.
    let translator = Translator()
    await replaceModel.runAutomaticLifecycle(for: snapB.input, wait: {})
    await replaceModel.run(using: translator)
    #expect(textB.knownOrCachedSourceLanguage == .resolved("en"))
    #expect(await translator.requests.isEmpty)

    // 3. Going offscreen after detection clears dwell credit so re-entering onscreen waits again;
    // session change and settings change while detecting also drop stale results.
    let dwellPost = PostRowModel(
      id: PostIdentity(postID: "p-dwell"), owner: owner1, revision: 1, author: nil,
      text: AttributedString("今日は新しい本を読んで静かな公園を散歩しました。"),
      createdAt: nil, counts: [:], media: [], quote: nil, repostedBy: nil, article: nil,
      available: true, translatable: true, language: "und")
    let dwellModel = PostTranslationModel()
    let dwellSnap1 = PostTranslationSnapshot.resolve(
      post: dwellPost, expanded: false, previewOnly: false, focalTranslation: nil,
      preferences: preferences, translationSettings: nil, translation: dwellModel,
      preferredLocalization: { "zh-Hans" })
    let waitCounter = Redraws()
    await dwellModel.runAutomaticLifecycle(
      for: dwellSnap1.input,
      wait: { waitCounter.count.withLock { $0 += 1 } })
    let dwellSnap2 = PostTranslationSnapshot.resolve(
      post: dwellPost, expanded: false, previewOnly: false, focalTranslation: nil,
      preferences: preferences, translationSettings: nil, translation: dwellModel,
      preferredLocalization: { "zh-Hans" })
    #expect(dwellSnap2.effectiveAutomatic)
    // Simulate scrolling offscreen before starting automatic translation.
    dwellModel.update(
      PostTranslationInput(
        request: dwellSnap2.input.request, embedded: dwellSnap2.input.embedded,
        automatic: dwellSnap2.input.automatic, eligible: dwellSnap2.input.eligible, active: false))
    await dwellModel.runAutomaticLifecycle(
      for: dwellSnap2.input,
      wait: { waitCounter.count.withLock { $0 += 1 } })
    #expect(waitCounter.count.withLock { $0 } == 2)

    // Settings change (adding "ja" to skip list) while detecting prevents stale unlock.
    let settingsPost = PostRowModel(
      id: PostIdentity(postID: "p-settings"), owner: owner1, revision: 1, author: nil,
      text: AttributedString("今日は新しい本を読んで静かな公園を散歩しました。"),
      createdAt: nil, counts: [:], media: [], quote: nil, repostedBy: nil, article: nil,
      available: true, translatable: true, language: "und")
    let settingsModel = PostTranslationModel()
    let settingsRedraws = Redraws()
    let settingsSnap1 = withObservationTracking {
      PostTranslationSnapshot.resolve(
        post: settingsPost, expanded: false, previewOnly: false, focalTranslation: nil,
        preferences: preferences, translationSettings: nil, translation: settingsModel,
        preferredLocalization: { "zh-Hans" })
    } onChange: {
      settingsRedraws.count.withLock { $0 += 1 }
    }
    let settingsStarted = TestEvents<Void>()
    let settingsRelease = TestSuspension()
    let settingsTask = Task {
      await settingsModel.runAutomaticLifecycle(
        for: settingsSnap1.input,
        wait: {},
        detect: { token in
          settingsStarted.send(())
          try? await settingsRelease.wait()
          return PostTranslationLanguageDetectionResult(
            language: "ja",
            textRevision: RoostDomain.Translation.revision(of: String(token.text.characters)))
        })
    }
    try await settingsStarted.next()
    preferences.set(.translationSkipLanguages, value: "en,ja")
    await preferences.flush()
    // The preference itself invalidates the first observation. Observe the replacement
    // separately so that an obsolete detection cannot hide behind that invalidation.
    #expect(settingsRedraws.count.withLock { $0 } == 1)
    let afterChange = Redraws()
    let settingsSnap2 = withObservationTracking {
      PostTranslationSnapshot.resolve(
        post: settingsPost, expanded: false, previewOnly: false, focalTranslation: nil,
        preferences: preferences, translationSettings: nil, translation: settingsModel,
        preferredLocalization: { "zh-Hans" })
    } onChange: {
      afterChange.count.withLock { $0 += 1 }
    }
    #expect(settingsSnap2.input.pendingLanguageCheck != settingsSnap1.input.pendingLanguageCheck)
    settingsModel.update(settingsSnap2.input)
    settingsRelease.release()
    await settingsTask.value
    #expect(afterChange.count.withLock { $0 } == 0)
    #expect(settingsPost.knownOrCachedSourceLanguage == .pending)
    #expect(settingsModel.attempt == nil)
    preferences.set(.translationSkipLanguages, value: "en")
    await preferences.flush()

    // Session change while detecting discards stale result.
    let sessionPost1 = PostRowModel(
      id: PostIdentity(postID: "p-session"), owner: owner1, revision: 1, author: nil,
      text: AttributedString("今日は新しい本を読んで静かな公園を散歩しました。"),
      createdAt: nil, counts: [:], media: [], quote: nil, repostedBy: nil, article: nil,
      available: true, translatable: true, language: "und")
    let sessionPost2 = PostRowModel(
      id: PostIdentity(postID: "p-session"), owner: owner2, revision: 1, author: nil,
      text: AttributedString("今日は新しい本を読んで静かな公園を散歩しました。"),
      createdAt: nil, counts: [:], media: [], quote: nil, repostedBy: nil, article: nil,
      available: true, translatable: true, language: "und")
    let sessionModel = PostTranslationModel()
    let sessionRedraws = Redraws()
    let sessionSnap1 = withObservationTracking {
      PostTranslationSnapshot.resolve(
        post: sessionPost1, expanded: false, previewOnly: false, focalTranslation: nil,
        preferences: preferences, translationSettings: nil, translation: sessionModel,
        preferredLocalization: { "zh-Hans" })
    } onChange: {
      sessionRedraws.count.withLock { $0 += 1 }
    }
    let sessionStarted = TestEvents<Void>()
    let sessionRelease = TestSuspension()
    let sessionTask = Task {
      await sessionModel.runAutomaticLifecycle(
        for: sessionSnap1.input,
        wait: {},
        detect: { token in
          sessionStarted.send(())
          try? await sessionRelease.wait()
          return PostTranslationLanguageDetectionResult(
            language: "ja",
            textRevision: RoostDomain.Translation.revision(of: String(token.text.characters)))
        })
    }
    try await sessionStarted.next()
    let sessionSnap2 = PostTranslationSnapshot.resolve(
      post: sessionPost2, expanded: false, previewOnly: false, focalTranslation: nil,
      preferences: preferences, translationSettings: nil, translation: sessionModel,
      preferredLocalization: { "zh-Hans" })
    sessionModel.update(sessionSnap2.input)
    sessionRelease.release()
    await sessionTask.value
    #expect(sessionRedraws.count.withLock { $0 } == 0)
    #expect(sessionPost2.knownOrCachedSourceLanguage == .pending)

    // 4. Unrelated row mutation keeps PostTranslationInput equal (no duplicate task restart) and
    // backfills the new row box from the model's cached detected language.
    var mutablePost = PostRowModel(
      id: PostIdentity(postID: "p-mutate"), owner: owner1, revision: 1, author: nil,
      text: AttributedString("This is an English post that receives a like."),
      createdAt: nil, counts: [:], media: [], quote: nil, repostedBy: nil, article: nil,
      available: true, translatable: true, language: "und")
    let mutateModel = PostTranslationModel()
    let beforeLike = PostTranslationSnapshot.resolve(
      post: mutablePost, expanded: false, previewOnly: false, focalTranslation: nil,
      preferences: preferences, translationSettings: nil, translation: mutateModel,
      preferredLocalization: { "zh-Hans" })
    mutablePost.viewer = [.liked: true]
    let afterLikeBeforeDetect = PostTranslationSnapshot.resolve(
      post: mutablePost, expanded: false, previewOnly: false, focalTranslation: nil,
      preferences: preferences, translationSettings: nil, translation: mutateModel,
      preferredLocalization: { "zh-Hans" })
    #expect(beforeLike.input == afterLikeBeforeDetect.input)

    // Detection runs on the original pending check; resolving the mutated copy reuses the model's
    // cached result and backfills the new box without another pending check.
    await mutateModel.runAutomaticLifecycle(for: beforeLike.input, wait: {})
    let afterLikeAfterDetect = PostTranslationSnapshot.resolve(
      post: mutablePost, expanded: false, previewOnly: false, focalTranslation: nil,
      preferences: preferences, translationSettings: nil, translation: mutateModel,
      preferredLocalization: { "zh-Hans" })
    #expect(!afterLikeAfterDetect.effectiveAutomatic)
    #expect(afterLikeAfterDetect.input.pendingLanguageCheck == nil)
    #expect(mutablePost.knownOrCachedSourceLanguage == .resolved("en"))
  }

  @Test func detectionCacheUsesExactTranslationRevisionForEquivalentUnicodeText() async throws {
    let owner = AccountRef(id: AccountID(userID: "reader"), sessionGeneration: 1)
    let preferences = PreferencesModel(
      store: PreferenceStore(persistence: try await PersistenceActor.open(inMemory: true)))
    await preferences.loadDevice()
    preferences.set(.automaticTranslation, value: "on")
    preferences.set(.translationSkipLanguages, value: "en")
    await preferences.flush()
    let model = PostTranslationModel()
    func row(_ text: String) -> PostRowModel {
      PostRowModel(
        id: PostIdentity(postID: "canonical"), owner: owner, revision: 1, author: nil,
        text: AttributedString(text), createdAt: nil, counts: [:], media: [], quote: nil,
        repostedBy: nil, article: nil, available: true, translatable: true, language: "und")
    }
    func input(_ post: PostRowModel) -> PostTranslationInput {
      PostTranslationSnapshot.resolve(
        post: post, expanded: false, previewOnly: false, focalTranslation: nil,
        preferences: preferences, translationSettings: nil, translation: model,
        preferredLocalization: { "zh-Hans" }
      ).input
    }
    let original = "A cafe\u{301} in Tokyo"
    let updated = "A café in Tokyo"
    #expect(original == updated)
    let initial = input(row(original))
    try #require(initial.pendingLanguageCheck != nil)
    await model.runAutomaticLifecycle(
      for: initial, wait: {},
      detect: { token in await TranslationLanguageDetector.detectOffMain(for: token) { _ in "en" } }
    )
    #expect(input(row(original)).pendingLanguageCheck == nil)
    let replacement = row(updated)
    let next = input(replacement)
    #expect(next.pendingLanguageCheck != nil)
    #expect(replacement.textRevision == RoostDomain.Translation.revision(of: updated))
  }
}
