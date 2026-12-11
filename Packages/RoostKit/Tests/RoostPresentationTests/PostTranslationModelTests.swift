import Foundation
import Observation
import RoostDomain
import RoostIdentity
import RoostProtocol
import RoostTestSupport
import Synchronization
import Testing

@testable import RoostUI

@MainActor struct PostTranslationModelTests {
  private final class Redraws: Sendable {
    let count = Mutex(0)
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
}
