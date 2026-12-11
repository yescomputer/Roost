public import Foundation
public import RoostCredentials
public import RoostDomain

/// Adapts `RoostCredentials.TranslationKeychainStore` to the domain `TranslationAPIKeyStoring` port.
public struct TranslationAPIKeyStore: TranslationAPIKeyStoring {
  private let store: TranslationKeychainStore

  public init(store: TranslationKeychainStore = TranslationKeychainStore()) {
    self.store = store
  }

  public func readKey(for serviceID: UUID) async throws -> String? {
    try await store.readKey(for: serviceID)
  }

  public func saveKey(_ key: String, for serviceID: UUID) async throws {
    try await store.saveKey(key, for: serviceID)
  }

  public func removeKey(for serviceID: UUID) async throws {
    try await store.removeKey(for: serviceID)
  }

  public func hasKey(for serviceID: UUID) async -> Bool {
    await store.hasKey(for: serviceID)
  }
}
