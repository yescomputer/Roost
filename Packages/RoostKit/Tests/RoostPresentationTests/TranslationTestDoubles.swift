import Foundation
import RoostDomain

@testable import RoostUI

/// Translation service configuration kept in memory.
actor InMemoryTranslationConfigStore: TranslationConfigurationStoring {
  var config: TranslationServiceConfiguration = .default
  func load() async throws -> TranslationServiceConfiguration { config }
  func save(_ configuration: TranslationServiceConfiguration) async throws {
    config = configuration
  }
}

/// Translation API keys kept in memory.
actor InMemoryTranslationKeyStore: TranslationAPIKeyStoring {
  var keys: [UUID: String] = [:]
  func readKey(for serviceID: UUID) async throws -> String? { keys[serviceID] }
  func saveKey(_ key: String, for serviceID: UUID) async throws { keys[serviceID] = key }
  func removeKey(for serviceID: UUID) async throws { keys.removeValue(forKey: serviceID) }
  func hasKey(for serviceID: UUID) async -> Bool { keys[serviceID] != nil }
}

/// A cloud translation test that always ends with `outcome`.
struct CloudTranslationTesterDouble: CloudTranslationTesting {
  var outcome: Result<RoostDomain.Translation, PostTranslationError> = .failure(.unavailable)
  func testConfiguration(
    _ service: CloudTranslationService, apiKey: String?, targetLanguage: String
  ) async -> Result<RoostDomain.Translation, PostTranslationError> {
    outcome
  }
}
