import Foundation
import RoostDomain
import Testing

@testable import RoostUI

@MainActor struct TranslationSettingsModelTests {
  private actor MemoryConfigStore: TranslationConfigurationStoring {
    var config: TranslationServiceConfiguration = .default
    func load() async throws -> TranslationServiceConfiguration { config }
    func save(_ configuration: TranslationServiceConfiguration) async throws {
      config = configuration
    }
  }

  private actor MemoryKeyStore: TranslationAPIKeyStoring {
    var keys: [UUID: String] = [:]
    func readKey(for serviceID: UUID) async throws -> String? { keys[serviceID] }
    func saveKey(_ key: String, for serviceID: UUID) async throws { keys[serviceID] = key }
    func removeKey(for serviceID: UUID) async throws { keys.removeValue(forKey: serviceID) }
    func hasKey(for serviceID: UUID) async -> Bool { keys[serviceID] != nil }
  }

  private struct MockTester: CloudTranslationTesting {
    let outcome: Result<RoostDomain.Translation, PostTranslationError>
    func testConfiguration(
      _ service: CloudTranslationService, apiKey: String?, targetLanguage: String
    ) async -> Result<RoostDomain.Translation, PostTranslationError> {
      outcome
    }
  }

  @Test func manageServicesAuthorizationDestinationResetAndPerServiceCacheClear() async throws {
    let configStore = MemoryConfigStore()
    let keyStore = MemoryKeyStore()
    @MainActor final class Recorder { var providers: [String] = [] }
    let cleared = Recorder()
    let tester = MockTester(
      outcome: .success(
        RoostDomain.Translation(
          sourceRevision: "sample", text: "示例译文", detectedSource: "en",
          provider: "cloud:test", providerDisplayName: "My OpenAI")))

    let model = TranslationSettingsModel(
      configStore: configStore,
      keyStore: keyStore,
      tester: tester,
      clearCacheForProvider: { providerKey in
        await MainActor.run { cleared.providers.append(providerKey) }
      })

    await model.load()
    #expect(model.configuration.selection == .x)
    #expect(!model.isUsingCloudService)

    let service = CloudTranslationService(
      name: "My OpenAI", kind: .openAICompatible, baseURL: "https://api.openai.com/v1",
      model: "gpt-4o-mini")
    #expect(await model.saveService(service, apiKey: "sk-secret-1"))
    #expect(model.hasKey(for: service.id))
    #expect(model.selectedService == nil)

    // Test configuration succeeds with fixed synthetic sample.
    await model.testService(service, unsavedAPIKey: nil, targetLanguage: "zh-Hans")
    if case .succeeded(_, let translated, _, _) = model.testState {
      #expect(translated == "示例译文")
    } else {
      Issue.record("Expected testState .succeeded")
    }

    // Authorize destination and select service.
    #expect(await model.authorizeService(service.id, select: true))
    #expect(model.isUsingCloudService)
    #expect(model.isActiveCloudServiceReadyForAuto)

    // Editing the base URL revokes authorization automatically.
    var edited = try #require(model.selectedService)
    edited.baseURL = "https://other.example.test/v1"
    #expect(await model.saveService(edited, apiKey: nil))
    #expect(!model.isActiveCloudServiceReadyForAuto)
    #expect(model.selectedService?.isAuthorizedForCurrentDestination == false)

    // Deleting removes Keychain key, clears that service's cache, and reverts selection to X.
    #expect(await model.deleteService(service.id))
    #expect(!model.hasKey(for: service.id))
    #expect(await !keyStore.hasKey(for: service.id))
    #expect(model.configuration.selection == .x)
    #expect(cleared.providers == [service.providerKey])
  }

  @Test func languageDetectorPrefersDeclaredLanguageAndFallsBackOnDevice() {
    #expect(
      TranslationLanguageDetector.resolveSourceLanguage(
        declared: "ja", embeddedSource: "en", text: "Hello world") == "ja")
    #expect(
      TranslationLanguageDetector.resolveSourceLanguage(
        declared: "und", embeddedSource: "fr", text: "Hello world") == "fr")
    #expect(
      TranslationLanguageDetector.resolveSourceLanguage(
        declared: "und", embeddedSource: nil,
        text: "今日は新しい本を読んで、静かな公園を散歩しました。 https://example.test @alice") == "ja")
    #expect(
      TranslationLanguageDetector.resolveSourceLanguage(
        declared: "qme", embeddedSource: nil, text: "https://example.test @alice") == nil)
  }

  @Test func startupLoadSkipsCacheCountingWhileSettingsRefreshPopulatesCounts() async throws {
    let configStore = MemoryConfigStore()
    let keyStore = MemoryKeyStore()
    var service = CloudTranslationService(
      name: "Cloud", kind: .openAICompatible, baseURL: "https://api.example.test/v1",
      model: "model-1")
    service.authorizedDestination = service.normalizedDestination
    try await configStore.save(
      TranslationServiceConfiguration(selection: .cloud(service.id), services: [service]))
    try await keyStore.saveKey("sk-test", for: service.id)

    actor CountRecorder {
      var calls: [String?] = []
      func count(_ providerKey: String?) -> Int {
        calls.append(providerKey)
        if providerKey == nil { return 5 }
        return providerKey == RoostDomain.Translation.xProvider ? 2 : 3
      }
    }
    let recorder = CountRecorder()
    let model = TranslationSettingsModel(
      configStore: configStore,
      keyStore: keyStore,
      tester: MockTester(outcome: .failure(.unavailable)),
      countCacheEntries: { providerKey in await recorder.count(providerKey) })

    // Startup loads configuration and Keychain presence without reading cache shards.
    await model.load(includeCacheCounts: false)
    #expect(model.loadState == .ready)
    #expect(model.isActiveCloudServiceReadyForAuto)
    #expect(await recorder.calls.isEmpty)
    #expect(model.totalCachedEntries == 0)

    // Opening Translation settings refreshes cache counts on demand.
    await model.refreshCacheCounts()
    #expect(await recorder.calls.count == 3)
    #expect(model.cacheEntryCounts[RoostDomain.Translation.xProvider] == 2)
    #expect(model.cacheEntryCounts[service.providerKey] == 3)
    #expect(model.totalCachedEntries == 5)
  }
}
