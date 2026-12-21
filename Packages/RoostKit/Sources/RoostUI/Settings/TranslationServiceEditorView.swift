import Foundation
import RoostDomain
import SwiftUI

struct TranslationServiceEditorView: View {
  let preferences: PreferencesModel
  let translation: TranslationSettingsModel
  let existing: CloudTranslationService?

  @State private var serviceID: UUID
  @State private var name: String
  @State private var kind: TranslationProviderKind
  @State private var baseURL: String
  @State private var model: String
  @State private var anthropicInferenceGeo: String
  @State private var deepLPreset: DeepLEndpointPreset
  @State private var deepLModelType: DeepLModelType
  @State private var apiKeyInput = ""
  @State private var clearingSavedKey = false
  @State private var confirmingDiscard = false
  /// The service as the editor opened it, to tell whether anything was changed.
  private let opened: CloudTranslationService
  @Environment(\.dismiss) private var dismiss

  init(
    preferences: PreferencesModel,
    translation: TranslationSettingsModel,
    existing: CloudTranslationService?
  ) {
    self.preferences = preferences
    self.translation = translation
    self.existing = existing
    let id = existing?.id ?? UUID()
    _serviceID = State(initialValue: id)
    _name = State(initialValue: existing?.name ?? "")
    _kind = State(initialValue: existing?.kind ?? .openAICompatible)
    _baseURL = State(
      initialValue: existing?.baseURL ?? TranslationProviderKind.openAICompatible.defaultBaseURL)
    _model = State(initialValue: existing?.model ?? "")
    _anthropicInferenceGeo = State(initialValue: existing?.anthropicInferenceGeo ?? "")
    _deepLPreset = State(initialValue: existing?.deepLPreset ?? .free)
    _deepLModelType = State(initialValue: existing?.deepLModelType ?? .automatic)
    opened = Self.service(
      id: id, name: existing?.name ?? "", kind: existing?.kind ?? .openAICompatible,
      baseURL: existing?.baseURL ?? TranslationProviderKind.openAICompatible.defaultBaseURL,
      model: existing?.model ?? "", anthropicInferenceGeo: existing?.anthropicInferenceGeo ?? "",
      deepLPreset: existing?.deepLPreset ?? .free,
      deepLModelType: existing?.deepLModelType ?? .automatic,
      authorizedDestination: existing?.authorizedDestination)
  }

  private static func service(
    id: UUID, name: String, kind: TranslationProviderKind, baseURL: String, model: String,
    anthropicInferenceGeo: String, deepLPreset: DeepLEndpointPreset,
    deepLModelType: DeepLModelType, authorizedDestination: String?
  ) -> CloudTranslationService {
    CloudTranslationService(
      id: id,
      name: name,
      kind: kind,
      baseURL: baseURL,
      model: kind.requiresModel ? model : "",
      anthropicInferenceGeo: kind == .anthropic ? anthropicInferenceGeo : nil,
      deepLPreset: kind == .deepL ? deepLPreset : .free,
      deepLModelType: kind == .deepL ? deepLModelType : .automatic,
      authorizedDestination: authorizedDestination
    ).reconcilingAuthorization()
  }

  private var draftService: CloudTranslationService {
    Self.service(
      id: serviceID, name: name, kind: kind, baseURL: baseURL, model: model,
      anthropicInferenceGeo: anthropicInferenceGeo, deepLPreset: deepLPreset,
      deepLModelType: deepLModelType, authorizedDestination: existing?.authorizedDestination)
  }

  /// A typed key, a removed one or any changed detail asks before closing.
  private var hasChanges: Bool {
    !apiKeyInput.isEmpty || clearingSavedKey || draftService != opened
  }

  private var hasSavedKey: Bool {
    !clearingSavedKey && translation.hasKey(for: serviceID)
  }

  private var effectiveTargetLanguage: String {
    TranslationTargetLanguage.effectiveIdentifier(
      configured: preferences.translationTargetLanguage,
      preferredLocalization: Bundle.main.preferredLocalizations.first)
  }

  var body: some View {
    NavigationStack {
      ReadingForm {
        providerSection
        credentialsSection
        testSection
        if let existing, existing.isAuthorizedForCurrentDestination {
          authorizationSection
        }
      }
      .navigationTitle(existing == nil ? "Add service" : "Edit service")
      .savingStatus(translation.saving)
      #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
      #endif
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          ModalCloseButton {
            if hasChanges { confirmingDiscard = true } else { dismiss() }
          }
          .disabled(translation.saving)
          .accessibilityIdentifier("translation-service-cancel")
        }
        ToolbarItem(placement: .confirmationAction) {
          Button("Save", role: .confirm) {
            Task {
              let saved = await translation.saveService(
                draftService,
                apiKey: apiKeyInput.isEmpty ? nil : apiKeyInput,
                clearKey: clearingSavedKey)
              if saved { dismiss() }
            }
          }
          .disabled(!draftService.isValidConfiguration || translation.saving)
          .accessibilityIdentifier("translation-service-save")
        }
      }
      .interactiveDismissDisabled(translation.saving || hasChanges)
      .alert("Discard changes?", isPresented: $confirmingDiscard) {
        Button("Discard changes", role: .destructive) { dismiss() }
        Button("Keep editing", role: .cancel) {}
      }
      .onAppear { translation.resetTestState() }
      .onDisappear { translation.resetTestState() }
    }
  }

  private var providerSection: some View {
    Section {
      Picker("Provider", selection: $kind) {
        ForEach(TranslationProviderKind.cloudCases, id: \.self) { item in
          Text(verbatim: providerKindTitle(item)).tag(item)
        }
      }
      .onChange(of: kind) { old, next in
        guard existing == nil || baseURL == old.defaultBaseURL else { return }
        if next == .deepL {
          deepLPreset = .free
          baseURL = DeepLEndpointPreset.free.defaultBaseURL
        } else {
          baseURL = next.defaultBaseURL
        }
        translation.resetTestState()
      }
      .accessibilityIdentifier("translation-editor-kind")

      TextField("Service name", text: $name)
        .accessibilityIdentifier("translation-editor-name")

      if kind == .deepL {
        Picker("DeepL endpoint", selection: $deepLPreset) {
          Text("Free (api-free.deepl.com)").tag(DeepLEndpointPreset.free)
          Text("Pro (api.deepl.com)").tag(DeepLEndpointPreset.pro)
          Text("Pro Japan (api-jp.deepl.com)").tag(DeepLEndpointPreset.proJapan)
          Text("Custom").tag(DeepLEndpointPreset.custom)
        }
        .onChange(of: deepLPreset) { _, preset in
          if preset != .custom {
            baseURL = preset.defaultBaseURL
          }
        }
        .accessibilityIdentifier("translation-editor-deepl-preset")
      }

      TextField("API base URL", text: $baseURL)
        #if os(iOS)
          .keyboardType(.URL)
          .textInputAutocapitalization(.never)
        #endif
        .autocorrectionDisabled()
        .onChange(of: baseURL) { _, value in
          if kind == .deepL {
            let matched = DeepLEndpointPreset.matching(baseURL: value)
            if matched != deepLPreset { deepLPreset = matched }
          }
        }
        .accessibilityIdentifier("translation-editor-url")

      if kind.requiresModel {
        TextField("Model", text: $model)
          #if os(iOS)
            .textInputAutocapitalization(.never)
          #endif
          .autocorrectionDisabled()
          .accessibilityIdentifier("translation-editor-model")
      }

      if kind == .anthropic {
        TextField("Inference region (optional)", text: $anthropicInferenceGeo)
          #if os(iOS)
            .textInputAutocapitalization(.never)
          #endif
          .autocorrectionDisabled()
          .accessibilityIdentifier("translation-editor-inference-geo")
      }

      if kind == .deepL {
        Picker("Model type", selection: $deepLModelType) {
          Text("Automatic").tag(DeepLModelType.automatic)
          Text("Quality optimized").tag(DeepLModelType.qualityOptimized)
          Text("Prefer quality optimized").tag(DeepLModelType.preferQualityOptimized)
          Text("Latency optimized").tag(DeepLModelType.latencyOptimized)
        }
        .accessibilityIdentifier("translation-editor-deepl-model-type")
      }
    } header: {
      Text("Service details")
    } footer: {
      if draftService.resolvedEndpointURL == nil {
        StatusRow(tone: .failure, Text("Enter a valid HTTPS API address and required model name."))
      } else if let endpoint = draftService.resolvedEndpointURL {
        Text("Request endpoint: \(endpoint.absoluteString)")
      }
    }
  }

  private var credentialsSection: some View {
    Section {
      SecureField(
        hasSavedKey ? "Saved in Keychain (enter to replace)" : "API key",
        text: $apiKeyInput
      )
      #if os(iOS)
        .textInputAutocapitalization(.never)
      #endif
      .autocorrectionDisabled()
      .accessibilityIdentifier("translation-editor-api-key")

      if hasSavedKey {
        Button("Remove saved API key", role: .destructive) {
          clearingSavedKey = true
          apiKeyInput = ""
        }
        .accessibilityIdentifier("translation-editor-clear-key")
      }
    } header: {
      Text("API key")
    } footer: {
      Text("Stored only in this device's non-sync Keychain and never included in backups or logs.")
    }
  }

  private var testSection: some View {
    Section {
      Button("Test configuration") {
        Task {
          await translation.testService(
            draftService,
            unsavedAPIKey: apiKeyInput.isEmpty ? nil : apiKeyInput,
            targetLanguage: effectiveTargetLanguage)
        }
      }
      .disabled(!draftService.isValidConfiguration || translation.testState == .testing)
      .accessibilityIdentifier("translation-editor-test")

      switch translation.testState {
      case .idle:
        EmptyView()
      case .testing:
        StatusRow(working: Text("Testing with sample post…"))
      case .succeeded(let sample, let translated, _, _):
        VStack(alignment: .leading, spacing: ReadingStyle.componentSpacing) {
          StatusRow(tone: .success, Text("Configuration works"))
          Text(verbatim: sample).font(.footnote).foregroundStyle(.secondary)
          Text(verbatim: translated).font(.subheadline)
        }
        .accessibilityIdentifier("translation-test-success")
      case .failed(let error):
        StatusRow(tone: .failure, Text(translationErrorMessage(error)))
          .accessibilityIdentifier("translation-test-failure")
      }
    } header: {
      Text("Connection test")
    } footer: {
      Text("Translates a fixed built-in sample sentence on demand. No real posts are sent.")
    }
  }

  private var authorizationSection: some View {
    Section {
      if draftService.isAuthorizedForCurrentDestination {
        StatusRow(tone: .success, Text("Authorized for current destination"))
      } else {
        StatusRow(
          tone: .unknown,
          Text(
            "Changing the API address resets authorization. You will be asked to confirm again before translating posts."
          ))
      }
    }
  }
}

nonisolated func translationErrorMessage(_ error: PostTranslationError) -> LocalizedStringResource {
  switch error {
  case .unauthorized:
    "Destination authorization required in Translation settings."
  case .missingAPIKey:
    "Add an API key in Translation settings."
  case .authentication:
    "Authentication failed. Check the API key."
  case .endpointOrModel:
    "Check the API address and model name."
  case .cooldown(let until):
    "X translation paused until \(until.formatted(date: .omitted, time: .standard))."
  case .quotaOrRateLimit:
    "Service quota or rate limit reached."
  case .invalidOutput:
    "The service returned an invalid or empty response."
  case .network:
    "Could not reach the translation service."
  case .unavailable:
    "The selected translation service isn't available."
  case .failed:
    "The translation could not be loaded."
  }
}

nonisolated func translationErrorMessageString(_ error: PostTranslationError) -> String {
  String(localized: translationErrorMessage(error))
}
