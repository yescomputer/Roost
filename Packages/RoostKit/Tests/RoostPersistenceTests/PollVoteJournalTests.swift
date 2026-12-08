import Foundation
import RoostDomain
import RoostIdentity
import RoostPersistence
import Testing

struct PollVoteJournalTests {
  private let owner = AccountRef(id: AccountID(userID: "synthetic-owner"), sessionGeneration: 1)
  private var target: PollVoteTarget {
    .init(owner: owner, post: .init(postID: "synthetic-post"), cardURI: "card://synthetic")
  }

  @Test func claimSurvivesRestartAndSessionRenewalWithoutBecomingConfirmed() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let first = PollVoteJournal(root: try ApplicationSupportRoot.temporaryForTesting(root))
    try await first.synchronize([owner])
    try await first.claim(.init("choice2"), for: target)
    let nextOwner = AccountRef(id: owner.id, sessionGeneration: 2)
    let next = PollVoteTarget(owner: nextOwner, post: target.post, cardURI: target.cardURI)
    let restored = PollVoteJournal(root: try ApplicationSupportRoot.temporaryForTesting(root))
    try await restored.synchronize([nextOwner])
    #expect(try await restored.receipt(for: next)?.confirmed == false)
    await #expect(throws: PollVoteError.uncertain) {
      try await restored.claim(.init("choice1"), for: next)
    }
    await #expect(throws: OwnershipError.superseded) { try await restored.receipt(for: target) }
    try await restored.confirm(.init("choice2"), for: next)
    #expect(try await restored.receipt(for: next)?.confirmed == true)
    try await restored.releaseUnsent(.init("choice2"), for: next)
    #expect(try await restored.receipt(for: next)?.confirmed == true)
  }

  @Test func otherAccountsAreIsolatedAndRemovalClearsOnlyTheirReceipts() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let otherOwner = AccountRef(id: AccountID(userID: "synthetic-other"), sessionGeneration: 1)
    let other = PollVoteTarget(owner: otherOwner, post: target.post, cardURI: target.cardURI)
    let journal = PollVoteJournal(root: try ApplicationSupportRoot.temporaryForTesting(root))
    try await journal.synchronize([owner, otherOwner])
    try await journal.claim(.init("choice1"), for: target)
    #expect(try await journal.receipt(for: other) == nil)
    try await journal.claim(.init("choice2"), for: other)
    // Omitting `owner` from synchronize must NOT complement-sweep its on-disk receipts.
    try await journal.synchronize([otherOwner])
    #expect(try await journal.receipt(for: other)?.choice == .init("choice2"))
    try await journal.synchronize([owner, otherOwner])
    #expect(try await journal.receipt(for: target)?.choice == .init("choice1"))
    // Authoritative removal wipes only `owner`'s receipts while preserving `otherOwner`.
    try await journal.removeAccount(owner.id)
    try await journal.synchronize([owner, otherOwner])
    #expect(try await journal.receipt(for: target) == nil)
    #expect(try await journal.receipt(for: other)?.choice == .init("choice2"))
  }

  @Test func unreadableReceiptFailsClosed() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let journal = PollVoteJournal(root: try ApplicationSupportRoot.temporaryForTesting(root))
    try await journal.synchronize([owner])
    try await journal.claim(.init("choice1"), for: target)
    let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)!
    let file = try #require((files.allObjects as? [URL])?.first { $0.pathExtension == "json" })
    try Data("corrupt".utf8).write(to: file)
    await #expect(throws: PollVoteError.corruptJournal) { try await journal.receipt(for: target) }
    await #expect(throws: PollVoteError.corruptJournal) {
      try await journal.claim(.init("choice2"), for: target)
    }
  }
}
