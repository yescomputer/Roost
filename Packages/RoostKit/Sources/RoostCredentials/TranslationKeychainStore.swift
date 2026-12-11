public import Foundation
import RoostIdentity

/// Stores cloud translation API keys strictly in a dedicated, non-synchronizing local Keychain
/// service (`kSecAttrSynchronizable: false`, `WhenUnlockedThisDeviceOnly`), completely separate
/// from X account credentials and XChat PINs.
public actor TranslationKeychainStore {
  private static let account = AccountID(provider: .x, userID: "translation-service-key")
  private let store: any SecretStore

  public init(
    store: any SecretStore = KeychainStore(
      service: KeychainStore.translationAPIKeyService, accessibility: .foreground)
  ) {
    self.store = store
  }

  private func secretKey(for serviceID: UUID) -> SecretKey {
    SecretKey(account: Self.account, audience: .xWeb, mode: .cookie, contextID: serviceID)
  }

  public func readKey(for serviceID: UUID) async throws -> String? {
    guard let data = try await store.read(secretKey(for: serviceID)) else { return nil }
    guard let raw = String(data: data, encoding: .utf8) else {
      throw SecretStoreError.corrupt
    }
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
  }

  public func saveKey(_ key: String, for serviceID: UUID) async throws {
    let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, trimmed.utf8.count <= 4096 else {
      throw SecretStoreError.corrupt
    }
    let slot = secretKey(for: serviceID)
    let existing = try await store.read(slot)
    try await store.replace(slot, expected: existing, value: Data(trimmed.utf8))
  }

  public func removeKey(for serviceID: UUID) async throws {
    let slot = secretKey(for: serviceID)
    let existing = try await store.read(slot)
    guard existing != nil else { return }
    try await store.replace(slot, expected: existing, value: nil)
  }

  public func hasKey(for serviceID: UUID) async -> Bool {
    (try? await readKey(for: serviceID)) != nil
  }
}
