import Foundation
import Observation
import RoostDomain
import RoostIdentity
import RoostText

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
  var pendingLanguageCheck: PostTranslationLanguageCheck? = nil
}

/// One visible post owns disclosure and cancellation; the session translator owns reuse.
@MainActor @Observable final class PostTranslationModel: LazyStateInitializable {
  private(set) var state = PostTranslationState.idle
  private(set) var lastError: PostTranslationError?
  private(set) var attempt: PostTranslationAttempt?
  /// Observed only while a row's source language is pending background detection, and incremented
  /// only when detection finishes as non-skipped so skipped rows never trigger an extra redraw.
  private var languageResolutionRevision: UInt64 = 0
  /// Not observed: the input changes with visibility and scene state on every scroll, and a new
  /// row's first input arrives while it appears. What a post shows changes only through
  /// `state`, and `update` resets a non-idle state whenever the request changes, so a view that
  /// reads `displayState` is still invalidated whenever its result can differ.
  @ObservationIgnored private var input: PostTranslationInput?
  @ObservationIgnored private var automaticAttempted = false
  @ObservationIgnored private var manualChoice = false
  // A like may replace a row while detection is running. Keep one result until the current
  // row has adopted it, without retaining either row's box.
  @ObservationIgnored private var detected: DetectedLanguage?
  private final class DetectedLanguage {
    let token: PostTranslationLanguageToken
    let result: PostTranslationLanguageDetectionResult
    var waited = false

    init(_ token: PostTranslationLanguageToken, _ result: PostTranslationLanguageDetectionResult) {
      self.token = token
      self.result = result
    }

    func matches(_ request: PostTranslationRequest) -> Bool {
      request.owner == token.owner && request.post == token.post
        && request.textRevision == result.textRevision
    }
  }

  private struct RenderedTranslationCache: Equatable {
    let translation: RoostDomain.Translation
    let original: TextDocument?
    let body: ReadingBody
  }
  @ObservationIgnored private var renderedTranslationCache: RenderedTranslationCache?

  /// Whether a request reached this model; the post keeps building its request from then on.
  var hasRequest: Bool { input?.request != nil }

  func detection(for token: PostTranslationLanguageToken, observing: Bool)
    -> PostTranslationLanguageDetectionResult?
  {
    if observing { _ = languageResolutionRevision }
    guard let detected, detected.token == token else { return nil }
    return detected.result
  }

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
      renderedTranslationCache = nil
      automaticAttempted = false
      manualChoice = false
    }
    input = next
    if let detected {
      if let pending = next.pendingLanguageCheck {
        if detected.token != pending.token { self.detected = nil }
      } else if next.request.map(detected.matches) != true {
        self.detected = nil
      }
      if !next.active || !next.eligible || !next.automatic { detected.waited = false }
    }
    if !next.active || !next.automatic || !next.eligible {
      if attempt?.automatic == true { suspend() }
      if !next.automatic, automaticAttempted, !manualChoice {
        state = .idle
        lastError = nil
        automaticAttempted = false
      }
    }
  }

  typealias OffMainLanguageDetector =
    @Sendable (PostTranslationLanguageToken) async -> PostTranslationLanguageDetectionResult?

  /// Wait once for visibility. Unknown languages are checked before the automatic request
  /// is constructed. When allowed, a redraw constructs it using the latest service settings.
  func runAutomaticLifecycle(
    for current: PostTranslationInput,
    wait: @MainActor () async throws -> Void = { try await Task.sleep(for: .milliseconds(300)) },
    detect: OffMainLanguageDetector = { await TranslationLanguageDetector.detectOffMain(for: $0) }
  ) async {
    guard !Task.isCancelled else { return }
    update(current)
    guard current.active, current.eligible, canAttemptAutomatically else { return }
    if current.automatic {
      if detected?.waited == true {
        detected?.waited = false
      } else {
        do { try await wait() } catch { return }
      }
      guard !Task.isCancelled, input == current else { return }
      startAutomatically()
      return
    }
    guard let pending = current.pendingLanguageCheck else { return }
    if let cached = detection(for: pending.token, observing: false),
      pending.skipLanguages.shouldSkip(sourceLanguage: cached.language)
    {
      return
    }

    do { try await wait() } catch { return }
    guard !Task.isCancelled, input == current, canAttemptAutomatically else { return }
    if detected?.token != pending.token {
      guard let result = await detect(pending.token),
        !Task.isCancelled, input == current, canAttemptAutomatically
      else { return }
      pending.cacheTarget(result)
      detected = DetectedLanguage(pending.token, result)
    }
    guard let detected, !pending.skipLanguages.shouldSkip(sourceLanguage: detected.result.language)
    else { return }
    detected.waited = true
    languageResolutionRevision &+= 1
  }

  private var canAttemptAutomatically: Bool {
    !automaticAttempted && !manualChoice && state == .idle
  }

  func startAutomatically() {
    guard let input, input.automatic, input.eligible, input.active,
      canAttemptAutomatically
    else { return }
    automaticAttempted = true
    request(automatic: true)
  }

  func toggle(_ input: PostTranslationInput) {
    update(input)
    detected?.waited = false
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
    detected?.waited = false
    manualChoice = true
    request(automatic: false, forceRefresh: true)
  }

  func retranslate(_ input: PostTranslationInput) {
    update(input)
    detected?.waited = false
    manualChoice = true
    request(automatic: false, forceRefresh: true)
  }

  /// An automatic translation that needs no request (X's own, embedded in the post, or one
  /// the translator already holds in memory) shows at once, so a row draws it in its first
  /// frame instead of waiting for visibility and swapping it in. True when it did.
  @discardableResult
  func adoptReadyTranslation(
    _ next: PostTranslationInput, translator: (any PostTranslating)?
  ) -> Bool {
    guard state == .idle, next.automatic, next.eligible, let request = next.request,
      let ready = Self.embeddedTranslation(for: request, in: next)
        ?? translator?.cachedTranslation(for: request)
    else { return false }
    update(next)
    guard canAttemptAutomatically else { return false }
    automaticAttempted = true
    attempt = nil
    lastError = nil
    state = .translated(ready)
    return true
  }

  static func embeddedTranslation(
    for request: PostTranslationRequest, in input: PostTranslationInput
  ) -> RoostDomain.Translation? {
    guard request.providerKey == RoostDomain.Translation.xProvider,
      let embedded = input.embedded,
      embedded.destinationLanguage.map(XPostTranslation.target(for:))
        == XPostTranslation.target(for: request.target)
    else { return nil }
    return RoostDomain.Translation(
      sourceRevision: request.textRevision, text: embedded.text,
      detectedSource: embedded.sourceLanguage, provider: RoostDomain.Translation.xProvider)
  }

  private func request(automatic: Bool, forceRefresh: Bool = false) {
    guard let input, input.eligible, let request = input.request else { return }
    if !forceRefresh, let embedded = Self.embeddedTranslation(for: request, in: input) {
      attempt = nil
      lastError = nil
      state = .translated(embedded)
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
    detected?.waited = false
    guard let pending = attempt else { return }
    if pending.automatic { automaticAttempted = false }
    attempt = nil
    lastError = nil
    state = .idle
  }

  /// Renders a translation's rich text and script once per `(translation, original)` pair so
  /// repeated body evaluations reuse the cached `ReadingBody` without re-running `TextRenderer`.
  func renderedBody(
    for translation: RoostDomain.Translation,
    original: TextDocument?,
    render: (RoostDomain.Translation, TextDocument?) -> AttributedString = {
      $0.rendered(original: $1)
    }
  ) -> ReadingBody {
    if let cached = renderedTranslationCache,
      cached.translation == translation,
      cached.original == original
    {
      return cached.body
    }
    let text = render(translation, original)
    let body = ReadingBody(text: text, script: TextScript(text))
    renderedTranslationCache = RenderedTranslationCache(
      translation: translation, original: original, body: body)
    return body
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
    shownTranslation: RoostDomain.Translation?,
    renderedText: AttributedString? = nil
  ) -> String? {
    guard expanded, post.available, !post.readOnlyHistory,
      let postID = post.id,
      focalOwner == post.owner,
      focalPost == postID,
      let shown = shownTranslation
    else { return nil }
    let rendered = String((renderedText ?? shown.rendered(original: post.textDocument)).characters)
    let text = rendered.isEmpty ? shown.text : rendered
    return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
  }
}

/// Per-body snapshot of a post's derived translation state, computed once per `TimelinePostView`
/// body evaluation and shared across its sections, menus, and translation lifecycle modifier.
struct PostTranslationSnapshot: Equatable {
  let isUsingCloudTranslation: Bool
  let canTranslate: Bool
  let effectiveAutomatic: Bool
  let showsTranslation: Bool
  let request: PostTranslationRequest?
  let input: PostTranslationInput
  let displayState: PostTranslationState
  let failureReason: PostTranslationError?
  let shownTranslation: RoostDomain.Translation?
  let hasTranslationControls: Bool
  let displayMode: TranslationDisplayMode
  let shownBody: ReadingBody?
  let bilingualTranslatedBody: ReadingBody?
  let copyableFocalTranslation: String?

  var exportTranslation: PostImageTranslation? {
    guard let shown = shownTranslation, !shown.text.isEmpty else { return nil }
    return PostImageTranslation(
      text: shown.text, sourceLanguage: shown.detectedSource,
      providerName: shown.provider == RoostDomain.Translation.xProvider
        ? nil : (shown.providerDisplayName ?? shown.provider))
  }

  static func resolve(
    post: PostRowModel,
    expanded: Bool,
    previewOnly: Bool,
    focalTranslation: FocalPostTranslation?,
    preferences: PreferencesModel?,
    translationSettings: TranslationSettingsModel?,
    translation: PostTranslationModel,
    preferredLocalization: () -> String? = { Bundle.main.preferredLocalizations.first },
    sourceLanguage: (() -> String?)? = nil,
    renderTranslation: ((RoostDomain.Translation, TextDocument?) -> AttributedString)? = nil
  ) -> PostTranslationSnapshot {
    let isUsingCloud = translationSettings?.isUsingCloudService == true
    let canTranslate = Self.canTranslate(post: post, isUsingCloudTranslation: isUsingCloud)
    let displayMode = preferences?.translationDisplayMode ?? .translation
    let automaticResolution = Self.evaluateAutomatic(
      post: post, expanded: expanded, previewOnly: previewOnly, canTranslate: canTranslate,
      focalTranslation: focalTranslation, displayMode: displayMode,
      isUsingCloudTranslation: isUsingCloud, preferences: preferences,
      translationSettings: translationSettings, translation: translation,
      sourceLanguage: sourceLanguage, allowPendingDetection: true)
    let effectiveAutomatic = automaticResolution.isEnabled
    let showsTranslation =
      expanded || preferences?.previewTranslation != false || effectiveAutomatic
    let wanted =
      translation.hasRequest || (canTranslate && !previewOnly && effectiveAutomatic)
    let request: PostTranslationRequest? =
      if wanted, let id = post.id, let revision = post.textRevision {
        Self.makeRequest(
          post: post, id: id, revision: revision,
          isUsingCloudTranslation: isUsingCloud, preferences: preferences,
          translationSettings: translationSettings, preferredLocalization: preferredLocalization)
      } else {
        nil
      }
    let input = PostTranslationInput(
      request: request,
      embedded: isUsingCloud ? nil : post.translation,
      automatic: effectiveAutomatic,
      eligible: canTranslate && !previewOnly,
      active: !previewOnly,
      pendingLanguageCheck: automaticResolution.pendingCheck)
    let displayState: PostTranslationState =
      showsTranslation ? translation.displayState(for: request) : .idle
    let failureReason: PostTranslationError? =
      displayState == .failed ? translation.failureReason(for: request) : nil
    let shownTranslation: RoostDomain.Translation? =
      showsTranslation ? displayState.visibleTranslation(for: request?.textRevision) : nil
    let hasTranslationControls: Bool =
      if !showsTranslation {
        false
      } else {
        switch displayState {
        case .translating, .unavailable, .failed: true
        case .idle, .translated: shownTranslation != nil || canTranslate
        }
      }
    let translatedBody: ReadingBody? = shownTranslation.map { shown in
      if let renderTranslation {
        return translation.renderedBody(
          for: shown, original: post.textDocument, render: renderTranslation)
      }
      return translation.renderedBody(for: shown, original: post.textDocument)
    }
    let shownBody: ReadingBody?
    let bilingualTranslatedBody: ReadingBody?
    if let translatedBody {
      if displayMode == .bilingual {
        shownBody = post.readingBody
        bilingualTranslatedBody = translatedBody
      } else {
        shownBody = translatedBody
        bilingualTranslatedBody = nil
      }
    } else {
      shownBody = post.readingBody
      bilingualTranslatedBody = nil
    }
    let copyableFocalTranslation = PostTranslationCopy.focalTranslatedText(
      post: post, expanded: expanded,
      focalOwner: focalTranslation?.owner, focalPost: focalTranslation?.post,
      shownTranslation: shownTranslation,
      renderedText: translatedBody?.text)
    return PostTranslationSnapshot(
      isUsingCloudTranslation: isUsingCloud,
      canTranslate: canTranslate,
      effectiveAutomatic: effectiveAutomatic,
      showsTranslation: showsTranslation,
      request: request,
      input: input,
      displayState: displayState,
      failureReason: failureReason,
      shownTranslation: shownTranslation,
      hasTranslationControls: hasTranslationControls,
      displayMode: displayMode,
      shownBody: shownBody,
      bilingualTranslatedBody: bilingualTranslatedBody,
      copyableFocalTranslation: copyableFocalTranslation)
  }

  static func askedInput(
    post: PostRowModel,
    expanded: Bool,
    previewOnly: Bool,
    focalTranslation: FocalPostTranslation?,
    preferences: PreferencesModel?,
    translationSettings: TranslationSettingsModel?,
    translation: PostTranslationModel? = nil,
    preferredLocalization: () -> String? = { Bundle.main.preferredLocalizations.first },
    sourceLanguage: (() -> String?)? = nil
  ) -> PostTranslationInput {
    let isUsingCloud = translationSettings?.isUsingCloudService == true
    let canTranslate = Self.canTranslate(post: post, isUsingCloudTranslation: isUsingCloud)
    let displayMode = preferences?.translationDisplayMode ?? .translation
    let effectiveAutomatic = Self.evaluateAutomatic(
      post: post, expanded: expanded, previewOnly: previewOnly, canTranslate: canTranslate,
      focalTranslation: focalTranslation, displayMode: displayMode,
      isUsingCloudTranslation: isUsingCloud, preferences: preferences,
      translationSettings: translationSettings, translation: translation,
      sourceLanguage: sourceLanguage, allowPendingDetection: false
    ).isEnabled
    let request: PostTranslationRequest? =
      if let id = post.id, let revision = post.textRevision {
        Self.makeRequest(
          post: post, id: id, revision: revision,
          isUsingCloudTranslation: isUsingCloud, preferences: preferences,
          translationSettings: translationSettings, preferredLocalization: preferredLocalization)
      } else {
        nil
      }
    return PostTranslationInput(
      request: request,
      embedded: isUsingCloud ? nil : post.translation,
      automatic: effectiveAutomatic,
      eligible: canTranslate && !previewOnly,
      active: !previewOnly)
  }

  /// Apply the visible row’s policy without creating disclosure state.
  static func prefetchRequest(
    post: PostRowModel, preferences: PreferencesModel,
    translationSettings: TranslationSettingsModel?, focalTranslation: FocalPostTranslation?
  ) async -> PostTranslationRequest? {
    let cloud = translationSettings?.isUsingCloudService == true
    guard post.filtered == nil, preferences.translateAhead,
      canTranslate(post: post, isUsingCloudTranslation: cloud)
    else { return nil }
    let decision = evaluateAutomatic(
      post: post, expanded: false, previewOnly: false, canTranslate: true,
      focalTranslation: focalTranslation, displayMode: preferences.translationDisplayMode,
      isUsingCloudTranslation: cloud, preferences: preferences,
      translationSettings: translationSettings,
      translation: nil, sourceLanguage: nil, allowPendingDetection: true)
    guard decision.isEnabled || decision.pendingCheck != nil else { return nil }
    if let check = decision.pendingCheck {
      guard let result = await TranslationLanguageDetector.detectOffMain(for: check.token)
      else { return nil }
      check.cacheTarget(result)
    }
    guard !Task.isCancelled, preferences.translateAhead else { return nil }
    let input = askedInput(
      post: post, expanded: false, previewOnly: false, focalTranslation: focalTranslation,
      preferences: preferences, translationSettings: translationSettings)
    guard input.automatic, input.eligible, let request = input.request,
      PostTranslationModel.embeddedTranslation(for: request, in: input) == nil
    else { return nil }
    return request
  }

  private static func canTranslate(post: PostRowModel, isUsingCloudTranslation: Bool) -> Bool {
    guard post.available, !post.readOnlyHistory, post.text?.characters.isEmpty == false else {
      return false
    }
    if isUsingCloudTranslation { return true }
    return post.translation != nil || post.translatable != false
  }

  private static func evaluateAutomatic(
    post: PostRowModel,
    expanded: Bool,
    previewOnly: Bool,
    canTranslate: Bool,
    focalTranslation: FocalPostTranslation?,
    displayMode: TranslationDisplayMode,
    isUsingCloudTranslation: Bool,
    preferences: PreferencesModel?,
    translationSettings: TranslationSettingsModel?,
    translation: PostTranslationModel?,
    sourceLanguage: (() -> String?)?,
    allowPendingDetection: Bool
  ) -> AutomaticResolution {
    guard displayMode != .original,
      preferences?.automaticTranslation == true
    else { return .disabled }
    let isReplyScene =
      post.replyTo != nil
      || (!expanded && focalTranslation != nil && focalTranslation?.post != post.id)
    let sceneEnabled =
      isReplyScene
      ? (preferences?.autoTranslateReplies != false)
      : (preferences?.autoTranslateTimelinePosts != false)
    guard sceneEnabled else { return .disabled }
    if isUsingCloudTranslation, translationSettings?.isActiveCloudServiceReadyForAuto != true {
      return .disabled
    }
    return .resolve(
      post, owner: post.owner, skipped: preferences?.translationSkipLanguages,
      translation: translation, sourceLanguage: sourceLanguage,
      mayDetect: allowPendingDetection && canTranslate && !previewOnly)
  }

  private static func makeRequest(
    post: PostRowModel,
    id: PostIdentity,
    revision: String,
    isUsingCloudTranslation: Bool,
    preferences: PreferencesModel?,
    translationSettings: TranslationSettingsModel?,
    preferredLocalization: () -> String?
  ) -> PostTranslationRequest {
    let effectiveTarget = TranslationTargetLanguage.effectiveIdentifier(
      configured: preferences?.translationTargetLanguage ?? TranslationTargetLanguage.appLocaleCode,
      preferredLocalization: preferredLocalization())
    let target =
      isUsingCloudTranslation
      ? effectiveTarget
      : XPostTranslation.target(for: effectiveTarget)
    let providerKey = translationSettings?.activeProviderKey ?? RoostDomain.Translation.xProvider
    let fingerprint = translationSettings?.activeConfigurationFingerprint ?? "x-v1"
    let sourceText: String? =
      providerKey == RoostDomain.Translation.xProvider
      ? nil
      : (post.readingBody.map { String($0.text.characters) }
        ?? post.text.map { String($0.characters) })
    return PostTranslationRequest(
      owner: post.owner, post: id, textRevision: revision, target: target,
      sourceText: sourceText, providerKey: providerKey, configurationFingerprint: fingerprint)
  }
}

/// Per-body snapshot of a quoted post's derived translation state, computed once per
/// `TimelineQuoteCard` body evaluation.
struct QuoteTranslationSnapshot: Equatable {
  let isUsingCloudTranslation: Bool
  let canTranslate: Bool
  let effectiveAutomatic: Bool
  let showsTranslation: Bool
  let request: PostTranslationRequest?
  let input: PostTranslationInput
  let displayState: PostTranslationState
  let failureReason: PostTranslationError?
  let shownTranslation: RoostDomain.Translation?
  let hasTranslationControls: Bool
  let displayMode: TranslationDisplayMode
  let displayedBody: ReadingBody?
  let bilingualTranslatedBody: ReadingBody?

  static func resolve(
    quote: QuoteRowModel,
    owner: AccountRef,
    previewOnly: Bool,
    history: Bool,
    preferences: PreferencesModel?,
    translationSettings: TranslationSettingsModel?,
    translation: PostTranslationModel,
    preferredLocalization: () -> String? = { Bundle.main.preferredLocalizations.first },
    sourceLanguage: (() -> String?)? = nil,
    renderTranslation: ((RoostDomain.Translation, TextDocument?) -> AttributedString)? = nil
  ) -> QuoteTranslationSnapshot {
    let isUsingCloud = translationSettings?.isUsingCloudService == true
    let canTranslate = Self.canTranslate(
      quote: quote, previewOnly: previewOnly, history: history,
      isUsingCloudTranslation: isUsingCloud)
    let displayMode = preferences?.translationDisplayMode ?? .translation
    let automaticResolution = Self.evaluateAutomatic(
      quote: quote, owner: owner, canTranslate: canTranslate, displayMode: displayMode,
      isUsingCloudTranslation: isUsingCloud, preferences: preferences,
      translationSettings: translationSettings, translation: translation,
      sourceLanguage: sourceLanguage, allowPendingDetection: true)
    let effectiveAutomatic = automaticResolution.isEnabled
    let showsTranslation =
      !previewOnly && !history
      && (preferences?.previewTranslation != false || effectiveAutomatic)
    let wanted =
      translation.hasRequest || (canTranslate && effectiveAutomatic)
    let request: PostTranslationRequest? =
      if wanted, let id = quote.id, let revision = quote.textRevision {
        Self.makeRequest(
          quote: quote, owner: owner, id: id, revision: revision,
          isUsingCloudTranslation: isUsingCloud, preferences: preferences,
          translationSettings: translationSettings, preferredLocalization: preferredLocalization)
      } else {
        nil
      }
    let input = PostTranslationInput(
      request: request,
      embedded: isUsingCloud ? nil : quote.translation,
      automatic: effectiveAutomatic,
      eligible: canTranslate,
      active: !previewOnly && !history,
      pendingLanguageCheck: automaticResolution.pendingCheck)
    let displayState: PostTranslationState =
      showsTranslation ? translation.displayState(for: request) : .idle
    let failureReason: PostTranslationError? =
      displayState == .failed ? translation.failureReason(for: request) : nil
    let shownTranslation: RoostDomain.Translation? =
      showsTranslation ? displayState.visibleTranslation(for: request?.textRevision) : nil
    let hasTranslationControls: Bool =
      if !showsTranslation {
        false
      } else {
        switch displayState {
        case .translating, .unavailable, .failed: true
        case .idle, .translated: shownTranslation != nil || canTranslate
        }
      }
    let translatedBody: ReadingBody? = shownTranslation.map { shown in
      if let renderTranslation {
        return translation.renderedBody(
          for: shown, original: quote.textDocument, render: renderTranslation)
      }
      return translation.renderedBody(for: shown, original: quote.textDocument)
    }
    let displayedBody: ReadingBody? =
      if let original = quote.text {
        if displayMode != .bilingual, let translatedBody {
          translatedBody
        } else {
          ReadingBody(text: original, script: quote.script ?? TextScript(original))
        }
      } else {
        nil
      }
    let bilingualTranslatedBody: ReadingBody? =
      displayMode == .bilingual ? translatedBody : nil
    return QuoteTranslationSnapshot(
      isUsingCloudTranslation: isUsingCloud,
      canTranslate: canTranslate,
      effectiveAutomatic: effectiveAutomatic,
      showsTranslation: showsTranslation,
      request: request,
      input: input,
      displayState: displayState,
      failureReason: failureReason,
      shownTranslation: shownTranslation,
      hasTranslationControls: hasTranslationControls,
      displayMode: displayMode,
      displayedBody: displayedBody,
      bilingualTranslatedBody: bilingualTranslatedBody)
  }

  static func askedInput(
    quote: QuoteRowModel,
    owner: AccountRef,
    previewOnly: Bool,
    history: Bool,
    preferences: PreferencesModel?,
    translationSettings: TranslationSettingsModel?,
    translation: PostTranslationModel? = nil,
    preferredLocalization: () -> String? = { Bundle.main.preferredLocalizations.first },
    sourceLanguage: (() -> String?)? = nil
  ) -> PostTranslationInput {
    let isUsingCloud = translationSettings?.isUsingCloudService == true
    let canTranslate = Self.canTranslate(
      quote: quote, previewOnly: previewOnly, history: history,
      isUsingCloudTranslation: isUsingCloud)
    let displayMode = preferences?.translationDisplayMode ?? .translation
    let effectiveAutomatic = Self.evaluateAutomatic(
      quote: quote, owner: owner, canTranslate: canTranslate, displayMode: displayMode,
      isUsingCloudTranslation: isUsingCloud, preferences: preferences,
      translationSettings: translationSettings, translation: translation,
      sourceLanguage: sourceLanguage, allowPendingDetection: false
    ).isEnabled
    let request: PostTranslationRequest? =
      if let id = quote.id, let revision = quote.textRevision {
        Self.makeRequest(
          quote: quote, owner: owner, id: id, revision: revision,
          isUsingCloudTranslation: isUsingCloud, preferences: preferences,
          translationSettings: translationSettings, preferredLocalization: preferredLocalization)
      } else {
        nil
      }
    return PostTranslationInput(
      request: request,
      embedded: isUsingCloud ? nil : quote.translation,
      automatic: effectiveAutomatic,
      eligible: canTranslate,
      active: !previewOnly && !history)
  }

  private static func canTranslate(
    quote: QuoteRowModel, previewOnly: Bool, history: Bool, isUsingCloudTranslation: Bool
  ) -> Bool {
    guard quote.available, !history, !previewOnly, quote.id != nil,
      quote.text?.characters.isEmpty == false
    else { return false }
    if isUsingCloudTranslation { return true }
    return quote.translation != nil || quote.translatable == true
  }

  private static func evaluateAutomatic(
    quote: QuoteRowModel,
    owner: AccountRef,
    canTranslate: Bool,
    displayMode: TranslationDisplayMode,
    isUsingCloudTranslation: Bool,
    preferences: PreferencesModel?,
    translationSettings: TranslationSettingsModel?,
    translation: PostTranslationModel?,
    sourceLanguage: (() -> String?)?,
    allowPendingDetection: Bool
  ) -> AutomaticResolution {
    guard displayMode != .original,
      preferences?.automaticTranslation == true,
      preferences?.autoTranslateQuotes != false
    else { return .disabled }
    if isUsingCloudTranslation, translationSettings?.isActiveCloudServiceReadyForAuto != true {
      return .disabled
    }
    return .resolve(
      quote, owner: owner, skipped: preferences?.translationSkipLanguages,
      translation: translation, sourceLanguage: sourceLanguage,
      mayDetect: allowPendingDetection && canTranslate)
  }

  private static func makeRequest(
    quote: QuoteRowModel,
    owner: AccountRef,
    id: PostIdentity,
    revision: String,
    isUsingCloudTranslation: Bool,
    preferences: PreferencesModel?,
    translationSettings: TranslationSettingsModel?,
    preferredLocalization: () -> String?
  ) -> PostTranslationRequest {
    let effectiveTarget = TranslationTargetLanguage.effectiveIdentifier(
      configured: preferences?.translationTargetLanguage ?? TranslationTargetLanguage.appLocaleCode,
      preferredLocalization: preferredLocalization())
    let target =
      isUsingCloudTranslation
      ? effectiveTarget
      : XPostTranslation.target(for: effectiveTarget)
    let providerKey = translationSettings?.activeProviderKey ?? RoostDomain.Translation.xProvider
    let fingerprint = translationSettings?.activeConfigurationFingerprint ?? "x-v1"
    let sourceText: String? =
      providerKey == RoostDomain.Translation.xProvider
      ? nil : quote.text.map { String($0.characters) }
    return PostTranslationRequest(
      owner: owner, post: id, textRevision: revision, target: target,
      sourceText: sourceText, providerKey: providerKey, configurationFingerprint: fingerprint)
  }
}
