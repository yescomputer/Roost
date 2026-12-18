import Foundation
import RoostDomain
import RoostIdentity
import SwiftUI
import Testing

@testable import RoostComposition
@testable import RoostUI

/// The motion and feedback rules that can be checked without drawing: a notice taps once
/// however many hosts show it, a translation already at hand shows in a row's first frame, and
/// a launch draws in the appearance the app showed last.
@MainActor
struct MotionFeedbackTests {
  private let account = AccountRef(id: AccountID(userID: "motion-user"), sessionGeneration: 1)
  private let post = PostIdentity(postID: "post-1")

  @Test func noticeTapsOnceAcrossHostsAndAgainOnlyAfterItWasGone() async throws {
    let ledger = NoticeHapticLedger()
    let notice = AnyHashable("The like couldn't be updated.")
    #expect(ledger.appear(notice))
    // A second tab's host, a pushed page or another window shows the same notice.
    #expect(!ledger.appear(notice))
    ledger.disappear(notice)
    // A tab switch hides one host and shows another in the same moment.
    ledger.disappear(notice)
    #expect(!ledger.appear(notice))
    ledger.disappear(notice)
    try await Task.sleep(for: .milliseconds(1_200))
    // Gone for more than a second: a new failure of the same kind taps again.
    #expect(ledger.appear(notice))
  }

  @Test func successNoticesShowWithoutATapAndFailuresTap() {
    #expect(NoticeTone.success.haptic == nil)
    #expect(NoticeTone.unknown.haptic == .unknown)
    #expect(NoticeTone.failure.haptic == .failure)
  }

  /// One vocabulary (D34 ④): a switch or a step the reader takes is a light impact, a failure an
  /// error, an unknown result a warning; nothing in it is a success.
  @Test func hapticVocabularyHasNoSuccess() {
    #expect(ReadingHaptic.press.feedback == .impact(weight: .light))
    #expect(ReadingHaptic.selection.feedback == .selection)
    #expect(ReadingHaptic.unknown.feedback == .warning)
    #expect(ReadingHaptic.failure.feedback == .error)
  }

  /// Only the reader's own vote taps, and only when it did not go through.
  @Test func pollVoteTapsOnlyWhenItFails() {
    #expect(PostPollView.voteHaptic(from: .submitting, to: .confirmed("a")) == nil)
    #expect(PostPollView.voteHaptic(from: .submitting, to: .unavailable) == .failure)
    #expect(PostPollView.voteHaptic(from: .submitting, to: .ready) == .failure)
    #expect(PostPollView.voteHaptic(from: .submitting, to: .uncertain) == .unknown)
    // A read-back or a refresh of the poll is silent.
    #expect(PostPollView.voteHaptic(from: nil, to: .confirmed("a")) == nil)
    #expect(PostPollView.voteHaptic(from: .ready, to: .unavailable) == nil)
  }

  /// A confirmed like taps when the reader answers yes, not when it is asked; a cancel is silent.
  @Test func confirmedLikeTapsOnTheAnswer() {
    let confirmation = ActionConfirmation(owner: account)
    confirmation.setActive(true)
    var performed = 0
    confirmation.request(
      owner: account, title: "Like", message: "", required: true, haptic: .press
    ) { performed += 1 }
    let asked = confirmation.pending?.id
    #expect(asked != nil)
    #expect(performed == 0)
    #expect(confirmation.confirm(asked ?? UUID()) == .press)
    #expect(performed == 1)

    confirmation.request(owner: account, title: "Like", message: "", required: true, haptic: .press)
    {
      performed += 1
    }
    confirmation.cancel()
    #expect(confirmation.confirm(UUID()) == nil)
    #expect(performed == 1)
  }

  private func request(provider: String = RoostDomain.Translation.xProvider)
    -> PostTranslationRequest
  {
    PostTranslationRequest(
      owner: account, post: post, textRevision: "r1", target: "zh-Hans", providerKey: provider)
  }

  @Test func automaticTranslationInMemoryShowsWithoutWaiting() {
    struct Cached: PostTranslating {
      let value: RoostDomain.Translation
      func translate(_ request: PostTranslationRequest) async throws(PostTranslationError)
        -> RoostDomain.Translation
      { throw .failed }
      func cachedTranslation(for request: PostTranslationRequest) -> RoostDomain.Translation? {
        value
      }
    }
    let translation = RoostDomain.Translation(
      sourceRevision: "r1", text: "你好", detectedSource: "en", provider: "cloud:test")
    let model = PostTranslationModel()
    let input = PostTranslationInput(
      request: request(provider: "cloud:test"), embedded: nil, automatic: true, eligible: true,
      active: false)
    #expect(model.adoptReadyTranslation(input, translator: Cached(value: translation)))
    #expect(model.state == .translated(translation))
    #expect(model.attempt == nil)
    // Already shown: nothing more to adopt, and no request is made.
    #expect(!model.adoptReadyTranslation(input, translator: Cached(value: translation)))
  }

  @Test func embeddedTranslationShowsWithoutWaitingButAManualChoiceIsKept() {
    let input = PostTranslationInput(
      request: request(),
      embedded: PostTranslation(text: "你好", sourceLanguage: "en", destinationLanguage: "zh"),
      automatic: true, eligible: true, active: true)
    let model = PostTranslationModel()
    #expect(model.adoptReadyTranslation(input, translator: nil))
    #expect(model.state.visibleTranslation(for: "r1")?.text == "你好")

    // The reader chose the original: a ready translation does not override that choice.
    model.toggle(input)
    #expect(model.state == .idle)
    #expect(!model.adoptReadyTranslation(input, translator: nil))

    // Not automatic: nothing is shown before the reader asks.
    let manual = PostTranslationModel()
    let asked = PostTranslationInput(
      request: request(), embedded: input.embedded, automatic: false, eligible: true,
      active: true)
    #expect(!manual.adoptReadyTranslation(asked, translator: nil))
    #expect(manual.state == .idle)
  }

  @Test func sharedTranslatorAnswersFromMemoryWithoutWaitingUntilCleared() async throws {
    struct Source: PostTranslating {
      func translate(_ request: PostTranslationRequest) async throws(PostTranslationError)
        -> RoostDomain.Translation
      {
        RoostDomain.Translation(
          sourceRevision: request.textRevision, text: "你好", detectedSource: "en",
          provider: request.providerKey)
      }
    }
    let translator = SharedPostTranslator(source: Source())
    #expect(translator.cachedTranslation(for: request()) == nil)
    let translated = try await translator.translate(request())
    #expect(translator.cachedTranslation(for: request()) == translated)
    // Another revision of the text is not answered by the old translation.
    let edited = PostTranslationRequest(
      owner: account, post: post, textRevision: "r2", target: "zh-Hans")
    #expect(translator.cachedTranslation(for: edited) == nil)
    await translator.clearCache(forProviderKey: RoostDomain.Translation.xProvider)
    #expect(translator.cachedTranslation(for: request()) == nil)
  }

  @Test func launchDrawsInTheAppearanceShownLast() {
    #expect(LaunchAppearance(stored: nil) == LaunchAppearance())
    let dim = LaunchAppearance(appearance: .dim, accent: .teal)
    #expect(LaunchAppearance(stored: dim.stored) == dim)
    #expect(LaunchAppearance(stored: "unknown values") == LaunchAppearance())
    #expect(LaunchAppearance(stored: "paper") == LaunchAppearance(appearance: .paper))
  }
}
