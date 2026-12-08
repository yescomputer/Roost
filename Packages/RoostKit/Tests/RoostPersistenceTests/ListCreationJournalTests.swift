import Foundation
import RoostDomain
import RoostIdentity
import RoostPersistence
import Testing

struct ListCreationJournalTests {
  private let owner = AccountRef(id: AccountID(userID: "list-owner"), sessionGeneration: 1)
  private let details = ListDetails(
    name: "Reading", description: "A few useful voices", isPrivate: true)

  @Test func coldRestartKeepsUnknownAttemptAndIdentifiedResultWithoutReplaying() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let first = ListCreationJournal(root: try ApplicationSupportRoot.temporaryForTesting(root))
    try await first.synchronize([owner])
    let receipt = try await first.claim(details, owner: owner)
    let restarted = ListCreationJournal(root: try ApplicationSupportRoot.temporaryForTesting(root))
    try await restarted.synchronize([owner])
    #expect(try await restarted.receipt(owner: owner) == receipt)
    await #expect(throws: ListManagementError.uncertainCreation) {
      try await restarted.claim(details, owner: owner)
    }
    try await restarted.identify("opaque-list", operation: receipt.operation, owner: owner)
    let cold = ListCreationJournal(root: try ApplicationSupportRoot.temporaryForTesting(root))
    try await cold.synchronize([owner])
    #expect(try await cold.receipt(owner: owner)?.listID == "opaque-list")
    await #expect(throws: ListManagementError.uncertainCreation) {
      try await cold.claim(details, owner: owner)
    }
    try await cold.confirm(operation: receipt.operation, owner: owner)
    #expect(try await cold.receipt(owner: owner)?.confirmed == true)
    #expect(try await cold.claim(details, owner: owner).operation != receipt.operation)
  }

  @Test func sessionReplacementAndAccountRemovalRejectOldCompletions() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let journal = ListCreationJournal(root: try ApplicationSupportRoot.temporaryForTesting(root))
    let other = AccountRef(id: AccountID(userID: "other-owner"), sessionGeneration: 1)
    let replacement = AccountRef(id: owner.id, sessionGeneration: 2)
    try await journal.synchronize([owner, other])
    let receipt = try await journal.claim(details, owner: owner)
    #expect(try await journal.receipt(owner: other) == nil)
    try await journal.synchronize([replacement, other])
    await #expect(throws: OwnershipError.superseded) {
      try await journal.identify("list", operation: receipt.operation, owner: owner)
    }
    #expect(try await journal.receipt(owner: replacement)?.operation == receipt.operation)
    // Synchronizing without `owner` (e.g. corrupt registration row) must NOT sweep disk receipts.
    try await journal.synchronize([other])
    try await journal.synchronize([replacement, other])
    #expect(try await journal.receipt(owner: replacement)?.operation == receipt.operation)
    // Authoritative removal wipes the removed account's receipt.
    try await journal.removeAccount(owner.id)
    try await journal.synchronize([replacement, other])
    #expect(try await journal.receipt(owner: replacement) == nil)
  }

  @Test func conflictingIdentityOrOperationCannotResolveAnUnknownCreate() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let journal = ListCreationJournal(root: try ApplicationSupportRoot.temporaryForTesting(root))
    try await journal.synchronize([owner])
    let receipt = try await journal.claim(details, owner: owner)
    await #expect(throws: ListManagementError.corruptJournal) {
      try await journal.confirm(operation: receipt.operation, owner: owner)
    }
    await #expect(throws: ListManagementError.corruptJournal) {
      try await journal.identify("list", operation: UUID(), owner: owner)
    }
    try await journal.identify("list", operation: receipt.operation, owner: owner)
    await #expect(throws: ListManagementError.corruptJournal) {
      try await journal.identify("other-list", operation: receipt.operation, owner: owner)
    }
    #expect(try await journal.receipt(owner: owner)?.listID == "list")
  }
}
