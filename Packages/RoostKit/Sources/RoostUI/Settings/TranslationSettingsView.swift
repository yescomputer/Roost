import Foundation
import RoostDomain
import SwiftUI

struct TranslationSettingsView: View {
  let preferences: PreferencesModel
  let translation: TranslationSettingsModel

  @State private var editingService: TranslationEditorPresentation?
  @State private var pendingAuthorization: CloudTranslationService?
  @State private var pendingDelete: CloudTranslationService?
  @State private var confirmingClearAll = false
  @Environment(\.locale) private var locale

  var body: some View {
    ReadingForm {
      serviceSection
      displayAndLanguageSection
      automaticSection
      cacheSection
      PreferencesStatus(preferences: preferences)
    }
    .navigationTitle("Translation")
    .savingStatus(preferences.saving)
    .accessibilityIdentifier("translation-settings")
    .task {
      if translation.loadState == .idle {
        await translation.load()
      } else {
        await translation.refreshCacheCounts()
      }
    }
    .sheet(item: $editingService) { presentation in
      TranslationServiceEditorView(
        preferences: preferences,
        translation: translation,
        existing: presentation.service)
    }
    .alert(
      "Allow sending post and article text?",
      isPresented: Binding(
        get: { pendingAuthorization != nil },
        set: { if !$0 { pendingAuthorization = nil } }),
      presenting: pendingAuthorization
    ) { service in
      Button("Allow and select") {
        Task { _ = await translation.authorizeService(service.id, select: true) }
      }
      Button("Cancel", role: .cancel) {}
    } message: { service in
      Text(
        "Roost will send post text and, if article translation is on, article paragraphs to \(service.destinationHost ?? service.baseURL) using \(service.displayName). X cookies and account credentials are never sent."
      )
    }
    .alert(
      "Remove translation service?",
      isPresented: Binding(
        get: { pendingDelete != nil },
        set: { if !$0 { pendingDelete = nil } }),
      presenting: pendingDelete
    ) { service in
      Button("Remove", role: .destructive) {
        Task { _ = await translation.deleteService(service.id) }
      }
      Button("Cancel", role: .cancel) {}
    } message: { service in
      Text(
        "This removes \(service.displayName), its saved API key from Keychain, and its cached translations."
      )
    }
    .alert("Clear all cached translations?", isPresented: $confirmingClearAll) {
      Button("Clear cache", role: .destructive) {
        Task { await translation.clearAllCache() }
      }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text("Cached translations on this device will be removed and re-fetched when needed.")
    }
  }

  private var serviceSection: some View {
    Section {
      HStack(spacing: ReadingStyle.columnSpacing) {
        Button {
          Task { _ = await translation.select(.x) }
        } label: {
          serviceLabel(selected: translation.configuration.selection == .x) {
            Text("X built-in translation").foregroundStyle(.primary)
            Text("Uses your X session. Default for Roost.")
              .font(.footnote).foregroundStyle(.secondary)
          }
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("translation-service-x")
        // The built-in service has no options; its check lines up with the cloud rows'.
        if !translation.configuration.services.isEmpty {
          Color.clear.frame(width: ReadingStyle.minimumTap).accessibilityHidden(true)
        }
      }

      ForEach(translation.configuration.services) { service in
        serviceRow(service)
      }

      Button("Add translation service", systemImage: "plus") {
        editingService = TranslationEditorPresentation(service: nil)
      }
      .accessibilityIdentifier("translation-add-service")
    } header: {
      Text("Translation service")
    } footer: {
      Text(
        "One service is active at a time with no automatic fallback. Cloud services never receive X cookies or account credentials, and API keys stay in non-sync local Keychain."
      )
    }
  }

  private func serviceRow(_ service: CloudTranslationService) -> some View {
    let selected = translation.configuration.selection == .cloud(service.id)
    let hasKey = translation.hasKey(for: service.id)
    let authorized = service.isAuthorizedForCurrentDestination
    return HStack(spacing: ReadingStyle.columnSpacing) {
      Button {
        if authorized {
          Task { _ = await translation.select(.cloud(service.id)) }
        } else {
          pendingAuthorization = service
        }
      } label: {
        serviceLabel(selected: selected) {
          Text(verbatim: service.displayName).foregroundStyle(.primary)
          Group {
            Text(verbatim: serviceSubtitle(service)).lineLimit(1)
            if hasKey && authorized { Text("Authorized") }
          }
          .font(.footnote).foregroundStyle(.secondary)
          if !(hasKey && authorized) {
            // Inside the row, not a row of its own: the symbol stays beside its text instead
            // of taking the list's icon column.
            StatusRow(tone: .unknown, Text(serviceStatusLabel(hasKey: hasKey)))
              .labelStyle(.readingInline)
          }
        }
      }
      .buttonStyle(.plain)
      .accessibilityIdentifier("translation-service-" + service.id.uuidString)

      Menu {
        Button("Edit", systemImage: "pencil") {
          editingService = TranslationEditorPresentation(service: service)
        }
        if authorized {
          Button("Revoke authorization", systemImage: "hand.raised") {
            Task { _ = await translation.revokeAuthorization(service.id) }
          }
        } else {
          Button("Authorize destination", systemImage: "checkmark.shield") {
            pendingAuthorization = service
          }
        }
        if (translation.cacheEntryCounts[service.providerKey] ?? 0) > 0 {
          Button("Clear service cache", systemImage: "trash") {
            Task { await translation.clearCache(forProviderKey: service.providerKey) }
          }
        }
        Divider()
        Button("Remove", systemImage: "trash", role: .destructive) {
          pendingDelete = service
        }
      } label: {
        Image(systemName: "ellipsis")
          .frame(width: ReadingStyle.minimumTap, height: ReadingStyle.minimumTap)
          .contentShape(Rectangle())
      }
      .accessibilityLabel("Service options")
      .accessibilityIdentifier("translation-service-menu-" + service.id.uuidString)
    }
  }

  private var displayAndLanguageSection: some View {
    Section {
      Picker(
        preferenceTitle(.translationDisplayMode),
        selection: Binding(
          get: { preferences.translationDisplayMode },
          set: { preferences.set(.translationDisplayMode, value: $0.rawValue) })
      ) {
        ForEach(TranslationDisplayMode.allCases, id: \.self) { mode in
          Text(preferenceValue(.translationDisplayMode, mode.rawValue)).tag(mode)
        }
      }
      .disabled(!preferences.canWrite(.translationDisplayMode))
      .accessibilityIdentifier("setting-translationDisplayMode")

      Picker(
        preferenceTitle(.translationTargetLanguage),
        selection: Binding(
          get: { preferences.translationTargetLanguage },
          set: { preferences.set(.translationTargetLanguage, value: $0) })
      ) {
        ForEach(TranslationTargetLanguage.supportedCodes, id: \.self) { code in
          Text(verbatim: targetLanguageTitle(code)).tag(code)
        }
      }
      .disabled(!preferences.canWrite(.translationTargetLanguage))
      .accessibilityIdentifier("setting-translationTargetLanguage")

      NavigationLink {
        TranslationSkipLanguagesView(preferences: preferences)
      } label: {
        LabeledContent(preferenceTitle(.translationSkipLanguages)) {
          Text(verbatim: skipLanguagesSummary).lineLimit(1)
        }
      }
      .accessibilityIdentifier("open-translation-skip-languages")
    } header: {
      Text("Display and languages")
    } footer: {
      Text(
        "Skipped source languages only affect automatic translation. Manual translation stays available on every post."
      )
    }
  }

  private var automaticSection: some View {
    Section {
      readingPreferenceToggle(key: .automaticTranslation, preferences: preferences)
      if preferences.automaticTranslation {
        readingPreferenceToggle(key: .autoTranslateTimelinePosts, preferences: preferences)
        readingPreferenceToggle(key: .autoTranslateReplies, preferences: preferences)
        readingPreferenceToggle(key: .autoTranslateQuotes, preferences: preferences)
        readingPreferenceToggle(key: .autoTranslateArticles, preferences: preferences)
        readingPreferenceToggle(key: .translateAhead, preferences: preferences)
      }
      readingPreferenceToggle(key: .previewTranslation, preferences: preferences)
    } header: {
      Text("Automatic translation")
    } footer: {
      if preferences.translationDisplayMode == .original {
        Text(
          "Display mode is set to Original only, so posts stay in their original language until you tap Show translation."
        )
      } else if preferences.automaticTranslation && preferences.translateAhead {
        Text(
          "Roost translates up to 5 upcoming posts or replies, including their quotes, or 3 article paragraphs. Cloud services may charge for content you skip."
        )
      } else {
        Text(
          "Applies to visible posts, replies, and quoted posts when the app is active. Tap Show original to switch back."
        )
      }
      if preferences.automaticTranslation && preferences.autoTranslateArticles
        && preferences.translationDisplayMode != .original
      {
        if translation.isUsingCloudService {
          Text(
            "Article paragraphs are sent to your selected cloud service as you read. Each paragraph may incur a charge."
          )
        } else {
          Text(
            "With X selected, article paragraphs use installed Apple translation languages. If a language is unavailable, you’ll see the original."
          )
        }
      }
    }
  }

  private var cacheSection: some View {
    Section {
      let activeKey = translation.activeProviderKey
      let activeCount = translation.cacheEntryCounts[activeKey] ?? 0
      LabeledContent("Cached translations") {
        Text(verbatim: "\(translation.totalCachedEntries)")
      }
      .accessibilityIdentifier("translation-cache-count")

      Button("Clear active service cache") {
        Task { await translation.clearCache(forProviderKey: activeKey) }
      }
      .disabled(translation.clearingCache || activeCount == 0)
      .accessibilityIdentifier("translation-clear-active-cache")

      let device = RoostDomain.Translation.deviceArticleProvider
      if (translation.cacheEntryCounts[device] ?? 0) > 0 {
        Button("Clear on-device article translations") {
          Task { await translation.clearCache(forProviderKey: device) }
        }.disabled(translation.clearingCache)
      }
      Button("Clear all cached translations", role: .destructive) {
        confirmingClearAll = true
      }
      .disabled(translation.clearingCache || translation.totalCachedEntries == 0)
      .accessibilityIdentifier("translation-clear-all-cache")
    } header: {
      Text("On-device cache")
    } footer: {
      Text(
        "Translations are cached on this device per account, post version, language, and service configuration."
      )
      Text(
        "Reading history only shows matching translations from this device. It never requests new ones."
      )
    }
  }

  /// A service's lines, then its check when chosen, the whole row one target.
  private func serviceLabel<Lines: View>(
    selected: Bool, @ViewBuilder lines: () -> Lines
  ) -> some View {
    HStack(spacing: ReadingStyle.columnSpacing) {
      VStack(alignment: .leading, spacing: ReadingStyle.lineGap) { lines() }
      Spacer(minLength: 0)
      if selected {
        Image(systemName: "checkmark").foregroundStyle(.tint).accessibilityHidden(true)
      }
    }
    .contentShape(Rectangle())
    .accessibilityAddTraits(selected ? .isSelected : [])
  }

  private func serviceSubtitle(_ service: CloudTranslationService) -> String {
    let host = service.destinationHost ?? service.baseURL
    if service.kind.requiresModel, !service.trimmedModel.isEmpty {
      return "\(providerKindTitle(service.kind)) · \(service.trimmedModel) · \(host)"
    }
    return "\(providerKindTitle(service.kind)) · \(host)"
  }

  private func serviceStatusLabel(hasKey: Bool) -> LocalizedStringKey {
    hasKey ? "Needs destination authorization" : "Missing API key"
  }

  private func targetLanguageTitle(_ code: String) -> String {
    if code == TranslationTargetLanguage.appLocaleCode {
      return String(localized: "Follow app language")
    }
    return locale.localizedString(forIdentifier: code) ?? code
  }

  private var skipLanguagesSummary: String {
    let codes = preferences.translationSkipLanguages.codes
    if codes.isEmpty { return String(localized: "None") }
    return codes.map { locale.localizedString(forLanguageCode: $0) ?? $0 }.joined(separator: ", ")
  }
}

private struct TranslationEditorPresentation: Identifiable {
  let id = UUID()
  let service: CloudTranslationService?
}

struct TranslationSkipLanguagesView: View {
  let preferences: PreferencesModel
  @Environment(\.locale) private var locale

  var body: some View {
    ReadingForm {
      Section {
        ForEach(TranslationSkipLanguages.supportedCodes, id: \.self) { code in
          let selected = preferences.translationSkipLanguages.contains(code)
          Button {
            let next = preferences.translationSkipLanguages.toggling(code)
            preferences.set(.translationSkipLanguages, value: next.storedValue)
          } label: {
            HStack {
              Text(verbatim: locale.localizedString(forLanguageCode: code) ?? code)
                .foregroundStyle(.primary)
              Spacer()
              if selected {
                Image(systemName: "checkmark").foregroundStyle(.tint)
              }
            }
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .disabled(!preferences.canWrite(.translationSkipLanguages))
          .accessibilityIdentifier("translation-skip-" + code)
        }
      } footer: {
        Text(
          "Posts written in these languages are skipped during automatic translation. You can still translate them manually."
        )
      }
      if !preferences.translationSkipLanguages.codes.isEmpty {
        Section {
          Button("Clear skipped languages", role: .destructive) {
            preferences.set(.translationSkipLanguages, value: "")
          }
          .disabled(!preferences.canWrite(.translationSkipLanguages))
          .accessibilityIdentifier("translation-skip-clear")
        }
      }
    }
    .navigationTitle("Skip source languages")
  }
}

func providerKindTitle(_ kind: TranslationProviderKind) -> String {
  switch kind {
  case .x: String(localized: "X built-in")
  case .openAICompatible: String(localized: "OpenAI-compatible")
  case .anthropic: String(localized: "Anthropic")
  case .gemini: String(localized: "Gemini")
  case .deepL: String(localized: "DeepL")
  }
}
