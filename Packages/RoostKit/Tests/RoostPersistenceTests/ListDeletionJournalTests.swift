import Foundation
import RoostDomain
import RoostIdentity
import RoostPersistence
import Testing

struct ListDeletionJournalTests {
  @Test func acknowledgedDeletionSurvivesRestartAndCannotBeReplaced() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let owner = AccountRef(id: AccountID(userID: "synthetic-owner"), sessionGeneration: 1)
    let first = ListDeletionJournal(root: try ApplicationSupportRoot.temporaryForTesting(root))
    try await first.synchronize([owner])
    let receipt = try await first.claimDeletion(list: "list", owner: owner)
    await #expect(throws: ListManagementError.corruptJournal) {
      try await first.confirmDeletion(receipt, owner: owner)
    }
    try await first.acknowledgeDeletion(receipt, owner: owner)
    let reopened = ListDeletionJournal(root: try ApplicationSupportRoot.temporaryForTesting(root))
    try await reopened.synchronize([owner])
    #expect(try await reopened.deletion(list: "list", owner: owner)?.acknowledged == true)
    await #expect(throws: ListManagementError.unconfirmed) {
      try await reopened.claimDeletion(list: "list", owner: owner)
    }
    try await reopened.confirmDeletion(receipt, owner: owner)
    #expect(try await reopened.deletion(list: "list", owner: owner)?.confirmed == true)
    let other = AccountRef(id: AccountID(userID: "other"), sessionGeneration: 1)
    try await reopened.synchronize([owner, other])
    #expect(try await reopened.deletion(list: "list", owner: other) == nil)
    let replacement = AccountRef(id: owner.id, sessionGeneration: 2)
    try await reopened.synchronize([replacement, other])
    await #expect(throws: OwnershipError.superseded) {
      try await reopened.confirmDeletion(receipt, owner: owner)
    }
    #expect(try await reopened.deletion(list: "list", owner: replacement)?.confirmed == true)
    // Synchronizing without `owner` must NOT sweep its on-disk deletion receipts.
    try await reopened.synchronize([other])
    try await reopened.synchronize([replacement, other])
    #expect(try await reopened.deletion(list: "list", owner: replacement)?.confirmed == true)
    // Authoritative removal wipes the removed account's receipts.
    try await reopened.removeAccount(owner.id)
    try await reopened.synchronize([replacement, other])
    #expect(try await reopened.deletion(list: "list", owner: replacement) == nil)
  }
}
