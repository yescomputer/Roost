import Foundation
import RoostDomain
import RoostIdentity
import RoostText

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
    allowsAutomatic: Bool = true,
    reply: Bool = false,
    preferences: PreferencesModel?,
    translationSettings: TranslationSettingsModel?,
    translation: PostTranslationModel,
    preferredLocalization: () -> String? = { Bundle.main.preferredLocalizations.first },
    sourceLanguage: (() -> String?)? = nil,
    renderTranslation: ((RoostDomain.Translation, TextDocument?) -> AttributedString)? = nil
  ) -> QuoteTranslationSnapshot {
    let config = translationSettings?.configuration ?? .default
    let service = translation.manualChoice ? config.manual : config.automatic
    let isUsingCloud = service.isCloud
    let canTranslate = Self.canTranslate(
      quote: quote, previewOnly: previewOnly, history: history,
      isUsingCloudTranslation: isUsingCloud)
    let displayMode = preferences?.translationDisplayMode ?? .translation
    let automaticResolution = Self.evaluateAutomatic(
      quote: quote, owner: owner, canTranslate: canTranslate,
      displayMode: allowsAutomatic ? displayMode : .original,
      isUsingCloudTranslation: isUsingCloud, preferences: preferences,
      translationSettings: translationSettings, translation: translation,
      sourceLanguage: sourceLanguage, allowPendingDetection: true)
    let effectiveAutomatic = automaticResolution.isEnabled
    let showsTranslation =
      !previewOnly && !history
      && (preferences?.previewTranslation != false || effectiveAutomatic
        || translation.showsManualResult)
    let wanted =
      translation.hasRequest || (canTranslate && effectiveAutomatic)
    let request: PostTranslationRequest? =
      if wanted, let id = quote.id, let revision = quote.textRevision {
        Self.makeRequest(
          quote: quote, owner: owner, id: id, revision: revision,
          service: service, reply: reply, preferences: preferences,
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
    allowsAutomatic: Bool = true,
    reply: Bool = false,
    preferences: PreferencesModel?,
    translationSettings: TranslationSettingsModel?,
    translation: PostTranslationModel? = nil,
    manual: Bool = true,
    preferredLocalization: () -> String? = { Bundle.main.preferredLocalizations.first },
    sourceLanguage: (() -> String?)? = nil
  ) -> PostTranslationInput {
    let config = translationSettings?.configuration ?? .default
    let service = manual ? config.manual : config.automatic
    let isUsingCloud = service.isCloud
    let canTranslate = Self.canTranslate(
      quote: quote, previewOnly: previewOnly, history: history,
      isUsingCloudTranslation: isUsingCloud)
    let displayMode = preferences?.translationDisplayMode ?? .translation
    let effectiveAutomatic = Self.evaluateAutomatic(
      quote: quote, owner: owner, canTranslate: canTranslate,
      displayMode: allowsAutomatic ? displayMode : .original,
      isUsingCloudTranslation: isUsingCloud, preferences: preferences,
      translationSettings: translationSettings, translation: translation,
      sourceLanguage: sourceLanguage, allowPendingDetection: false
    ).isEnabled
    let request: PostTranslationRequest? =
      if let id = quote.id, let revision = quote.textRevision {
        Self.makeRequest(
          quote: quote, owner: owner, id: id, revision: revision,
          service: service, reply: reply, preferences: preferences,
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
    service: TranslationServiceSelection, reply: Bool,
    preferences: PreferencesModel?,
    translationSettings: TranslationSettingsModel?,
    preferredLocalization: () -> String?
  ) -> PostTranslationRequest {
    let effectiveTarget = TranslationTargetLanguage.effectiveIdentifier(
      configured: preferences?.translationTargetLanguage ?? TranslationTargetLanguage.appLocaleCode,
      preferredLocalization: preferredLocalization())
    let providerKey = service.providerKey
    let target = XPostTranslation.target(for: effectiveTarget, provider: providerKey)
    let fingerprint = (translationSettings?.configuration ?? .default).fingerprint(for: service)
    let sourceText: String? =
      !service.isCloud
      ? nil : quote.text.map { String($0.characters) }
    var request = PostTranslationRequest(
      owner: owner, post: id, textRevision: revision, target: target,
      sourceText: sourceText, providerKey: providerKey, configurationFingerprint: fingerprint)
    request.isReply = reply
    return request
  }
}
