import Foundation
import Observation
import RoostDomain
import RoostIdentity

/// The focal occurrence belongs to the reading page, independently of its replies query.
struct FocalPostTranslation: Equatable {
  let owner: AccountRef
  let post: PostIdentity
  let model: PostTranslationModel

  nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.owner == rhs.owner && lhs.post == rhs.post && lhs.model === rhs.model
  }
}

struct PostTranslationInput: Equatable {
  let request: PostTranslationRequest?
  let embedded: PostTranslation?
  let automatic: Bool
  let eligible: Bool
  let active: Bool
}

/// One visible post owns disclosure and cancellation; the session translator owns reuse.
@MainActor @Observable final class PostTranslationModel {
  private(set) var state = PostTranslationState.idle
  private(set) var lastError: PostTranslationError?
  private(set) var attempt: PostTranslationAttempt?
  /// Not observed: the input changes with visibility and scene state on every scroll, and a new
  /// row's first input arrives while it appears. What a post shows changes only through
  /// `state`, and `update` resets a non-idle state whenever the request changes, so a view that
  /// reads `displayState` is still invalidated whenever its result can differ.
  @ObservationIgnored private var input: PostTranslationInput?
  @ObservationIgnored private var automaticAttempted = false
  @ObservationIgnored private var manualChoice = false

  /// Whether a request reached this model; the post keeps building its request from then on.
  var hasRequest: Bool { input?.request != nil }

  func displayState(for request: PostTranslationRequest?) -> PostTranslationState {
    // Read `state` before the request check: a post renders before its first input arrives,
    // and only this read lets the later translation invalidate it.
    let state = state
    guard let request, input?.request == request else { return .idle }
    return state
  }

  func failureReason(for request: PostTranslationRequest?) -> PostTranslationError? {
    let error = lastError
    guard let request, input?.request == request, state == .failed else { return nil }
    return error
  }

  /// Called on every change of the post's input and again from its task. The same input
  /// leaves nothing to do: the previous call already settled the state it implies.
  func update(_ next: PostTranslationInput) {
    guard input != next else { return }
    if input?.request != next.request {
      // A new row's first input finds nothing to reset; skip the writes so its view is not
      // invalidated again.
      if state != .idle { state = .idle }
      if lastError != nil { lastError = nil }
      if attempt != nil { attempt = nil }
      automaticAttempted = false
      manualChoice = false
    }
    input = next
    if !next.active || !next.automatic || !next.eligible {
      if attempt?.automatic == true { suspend() }
      if !next.automatic, automaticAttempted, !manualChoice {
        state = .idle
        lastError = nil
        automaticAttempted = false
      }
    }
  }

  func startAutomatically() {
    guard let input, input.automatic, input.eligible, input.active,
      !automaticAttempted, !manualChoice, state == .idle
    else { return }
    automaticAttempted = true
    request(automatic: true)
  }

  func toggle(_ input: PostTranslationInput) {
    update(input)
    manualChoice = true
    if state.isShowing(for: input.request?.textRevision) {
      state = .idle
      lastError = nil
      attempt = nil
    } else {
      request(automatic: false, forceRefresh: false)
    }
  }

  func retry(_ input: PostTranslationInput) {
    update(input)
    manualChoice = true
    request(automatic: false, forceRefresh: true)
  }

  func retranslate(_ input: PostTranslationInput) {
    update(input)
    manualChoice = true
    request(automatic: false, forceRefresh: true)
  }

  private func request(automatic: Bool, forceRefresh: Bool = false) {
    guard let input, input.eligible, let request = input.request else { return }
    if !forceRefresh,
      request.providerKey == RoostDomain.Translation.xProvider,
      let embedded = input.embedded,
      embedded.destinationLanguage.map(XPostTranslation.target(for:))
        == XPostTranslation.target(for: request.target)
    {
      attempt = nil
      lastError = nil
      state = .translated(
        RoostDomain.Translation(
          sourceRevision: request.textRevision, text: embedded.text,
          detectedSource: embedded.sourceLanguage, provider: RoostDomain.Translation.xProvider))
    } else {
      lastError = nil
      state = .translating
      attempt = PostTranslationAttempt(
        request: request, automatic: automatic, forceRefresh: forceRefresh)
    }
  }

  func run(using translator: (any PostTranslating)?) async {
    guard let pending = attempt else { return }
    guard let translator else {
      lastError = .unavailable
      state = .unavailable
      attempt = nil
      return
    }
    do {
      let result = try await translator.translate(
        pending.request, forceRefresh: pending.forceRefresh)
      guard !Task.isCancelled, attempt == pending, input?.request == pending.request else { return }
      if result.applies(to: pending.request.textRevision) {
        lastError = nil
        state = .translated(result)
      } else {
        lastError = .invalidOutput
        state = .failed
      }
    } catch {
      guard !Task.isCancelled, attempt == pending, input?.request == pending.request else { return }
      lastError = error
      state = error == .unavailable ? .unavailable : .failed
    }
    if attempt == pending { attempt = nil }
  }

  func suspend() {
    guard let pending = attempt else { return }
    if pending.automatic { automaticAttempted = false }
    attempt = nil
    lastError = nil
    state = .idle
  }
}

/// Copy policy for post text and focal detail translations.
/// Original copy always returns the post's original text; translated copy is offered only
/// when the post is the detail page's current focal post (matching account, session, post ID,
/// and text revision) with a visible, non-empty translation.
nonisolated enum PostTranslationCopy {
  static func originalText(for post: PostRowModel) -> String? {
    guard let text = post.text else { return nil }
    let value = String(text.characters)
    return value.isEmpty ? nil : value
  }

  static func focalTranslatedText(
    post: PostRowModel,
    expanded: Bool,
    focalOwner: AccountRef?,
    focalPost: PostIdentity?,
    shownTranslation: RoostDomain.Translation?
  ) -> String? {
    guard expanded, post.available, !post.readOnlyHistory,
      let postID = post.id,
      focalOwner == post.owner,
      focalPost == postID,
      let shown = shownTranslation
    else { return nil }
    let rendered = String(shown.rendered(original: post.textDocument).characters)
    let text = rendered.isEmpty ? shown.text : rendered
    return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
  }
}
