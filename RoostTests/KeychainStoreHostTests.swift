import Foundation
import RoostCredentials
import RoostIdentity
import Security
import Testing

#if DEBUG
  @testable import RoostSynthetic
#endif

/// A renamed Keychain service and where its items must end up after the rename.
struct KeychainServiceRename: Sendable, CustomTestStringConvertible {
  let previousName: String
  let currentName: String
  let protection: SecretAccessibility
  var testDescription: String { previousName + " -> " + currentName }
}

/// These tests use the host app's real Keychain, so they never run alongside each other.
@Suite(.serialized) struct KeychainStoreHostTests {
  @Test func keychainRoundTripUsesIsolatedSyntheticService() async throws {
    let store = KeychainStore(service: "yes.computer.roost.tests.\(UUID().uuidString)")
    let key = SecretKey(
      account: AccountID(userID: "synthetic-keychain"), audience: .xWeb, mode: .cookie)
    let data = Data("SYNTHETIC-ONLY".utf8)
    try await store.replace(key, expected: nil, value: data)
    do {
      let read = try await store.read(key)
      #expect(read == data)
      try await store.replace(key, expected: data, value: nil)
      let removed = try await store.read(key)
      #expect(removed == nil)
    } catch {
      try? await store.replace(key, expected: data, value: nil)
      throw error
    }
  }

  @Test(arguments: [
    KeychainServiceRename(
      previousName: "dev.roost.Roost.credentials", currentName: KeychainStore.credentialsService,
      protection: .background),
    KeychainServiceRename(
      previousName: "dev.roost.Roost.chat-pin", currentName: KeychainStore.chatPINService,
      protection: .foreground),
  ])
  func keychainServiceRenamePreservesAccountItemsAndDoesNotRestoreRemovedSecrets(
    _ rename: KeychainServiceRename
  ) async throws {
    let key = SecretKey(
      account: AccountID(userID: UUID().uuidString), audience: .xWeb, mode: .cookie)
    let other = SecretKey(
      account: AccountID(userID: UUID().uuidString), audience: .xWeb, mode: .cookie)
    let original = Data("SYNTHETIC-ORIGINAL".utf8)
    let updated = Data("SYNTHETIC-UPDATED".utf8)
    let previous = KeychainStore(service: rename.previousName, accessibility: rename.protection)
    let current = KeychainStore(service: rename.currentName, accessibility: rename.protection)
    func removeTestItems() async throws {
      for store in [previous, current] {
        for item in [key, other] {
          if let data = try await store.read(item) {
            try await store.replace(item, expected: data, value: nil)
          }
        }
      }
    }
    do {
      try await previous.replace(key, expected: nil, value: original)
      try await previous.replace(other, expected: nil, value: updated)
      let moved = try await current.read(key)
      let oldItem = try await previous.read(key)
      let otherItem = try await previous.read(other)
      #expect(moved == original)
      #expect(oldItem == nil)
      #expect(otherItem == updated)

      try await current.replace(key, expected: original, value: updated)
      try await previous.replace(key, expected: nil, value: original)
      let reopened = KeychainStore(service: rename.currentName, accessibility: rename.protection)
      let winner = try await reopened.read(key)
      #expect(winner == updated)
      try await reopened.replace(key, expected: updated, value: nil)
      let oldAfterRemoval = try await previous.read(key)
      let newAfterRemoval = try await current.read(key)
      #expect(oldAfterRemoval == nil)
      #expect(newAfterRemoval == nil)
    } catch {
      try? await removeTestItems()
      throw error
    }
    try await removeTestItems()
  }
}
