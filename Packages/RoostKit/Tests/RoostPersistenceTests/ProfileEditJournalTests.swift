import Foundation
import RoostDomain
import RoostIdentity
import RoostPersistence
import RoostProtocol
import Testing

struct ProfileEditJournalTests {
  private let owner = AccountRef(id: AccountID(userID: "profile-owner"), sessionGeneration: 1)
  private let fields = OwnProfileFields(name: "A name", bio: "A bio", location: "", website: "")
  @Test func unknownAttemptSurvivesRestartAndCannotAutomaticallyResend() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let journal = ProfileEditJournal(root: try ApplicationSupportRoot.temporaryForTesting(root))
    try await journal.synchronize([owner])
    let receipt = try await journal.claim(fields, operation: UUID(), owner: owner)
    let cold = ProfileEditJournal(root: try ApplicationSupportRoot.temporaryForTesting(root))
    try await cold.synchronize([owner])
    #expect(try await cold.receipt(owner: owner) == receipt)
    await #expect(throws: ProfileEditingError.uncertain) {
      try await cold.claim(fields, operation: UUID(), owner: owner)
    }
    await #expect(throws: ProfileEditingError.corruptJournal) {
      try await cold.finish(operation: UUID(), owner: owner)
    }
    try await cold.finish(operation: receipt.operation, owner: owner)
    #expect(try await cold.receipt(owner: owner) == nil)
    let urls = try FileManager.default.contentsOfDirectory(
      at: root.appendingPathComponent("ProfileEditing"), includingPropertiesForKeys: nil)
    #expect(urls.isEmpty)
  }
  @Test func sessionReplacementAndRemovalCannotResolveAnotherOwnersIntent() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let journal = ProfileEditJournal(root: try ApplicationSupportRoot.temporaryForTesting(root))
    let other = AccountRef(id: AccountID(userID: "other"), sessionGeneration: 1)
    let replacement = AccountRef(id: owner.id, sessionGeneration: 2)
    try await journal.synchronize([owner, other])
    let receipt = try await journal.claim(fields, operation: UUID(), owner: owner)
    #expect(try await journal.receipt(owner: other) == nil)
    try await journal.synchronize([replacement, other])
    await #expect(throws: OwnershipError.superseded) {
      try await journal.finish(operation: receipt.operation, owner: owner)
    }
    #expect(try await journal.receipt(owner: replacement) == receipt)
    // Synchronizing without `owner` must NOT sweep its on-disk receipt.
    try await journal.synchronize([other])
    try await journal.synchronize([replacement, other])
    #expect(try await journal.receipt(owner: replacement) == receipt)
    // Authoritative removal wipes the removed account's receipt.
    try await journal.removeAccount(owner.id)
    try await journal.synchronize([replacement, other])
    #expect(try await journal.receipt(owner: replacement) == nil)
  }
}
