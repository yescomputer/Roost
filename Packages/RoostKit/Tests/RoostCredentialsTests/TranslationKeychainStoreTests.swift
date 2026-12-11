import Foundation
import RoostIdentity
import Testing

@testable import RoostCredentials

struct TranslationKeychainStoreTests {
  private actor MemorySecretStore: SecretStore {
    var items: [SecretKey: Data] = [:]
    func read(_ key: SecretKey) async throws -> Data? { items[key] }
    func replace(_ key: SecretKey, expected: Data?, value: Data?) async throws {
      guard items[key] == expected else { throw SecretStoreError.changed }
      items[key] = value
    }
  }

  @Test func translationKeychainServiceIsIsolatedFromXCredentialsAndChatPIN() {
    #expect(KeychainStore.translationAPIKeyService != KeychainStore.credentialsService)
    #expect(KeychainStore.translationAPIKeyService != KeychainStore.chatPINService)
    #expect(KeychainStore.translationAPIKeyService.hasSuffix(".translation-api-key"))
  }

  @Test func translationAPIKeysAreStoredUpdatedAndDeletedPerServiceID() async throws {
    let backing = MemorySecretStore()
    let store = TranslationKeychainStore(store: backing)
    let first = UUID()
    let second = UUID()

    #expect(try await store.readKey(for: first) == nil)
    #expect(await !store.hasKey(for: first))

    try await store.saveKey("  sk-first-secret  ", for: first)
    try await store.saveKey("deepl-second-secret", for: second)
    #expect(try await store.readKey(for: first) == "sk-first-secret")
    #expect(try await store.readKey(for: second) == "deepl-second-secret")
    #expect(await store.hasKey(for: first))

    try await store.saveKey("sk-first-rotated", for: first)
    #expect(try await store.readKey(for: first) == "sk-first-rotated")

    try await store.removeKey(for: first)
    #expect(try await store.readKey(for: first) == nil)
    #expect(try await store.readKey(for: second) == "deepl-second-secret")
  }
}
