import Foundation
import RoostDomain
import RoostIdentity
import Synchronization
import Testing

@testable import RoostPersistence

struct SensitiveSettingsJournalTests {
  let owner = AccountRef(id: AccountID(userID: "SYNTHETIC-owner"), sessionGeneration: 1)
  @Test func atomicClaimRefusesDuplicatesAndColdReceiptNeverLosesDispatch() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let journal = SensitiveSettingsJournal(
      root: try ApplicationSupportRoot.temporaryForTesting(root))
    let receipt = SensitiveSettingsAttempt(owner: owner, desired: true)
    try await journal.begin(receipt)
    #expect(!(await journal.canReconcile(receipt)))
    await #expect(throws: SensitiveSettingsJournalError.locked) { try await journal.begin(receipt) }
    var sent = receipt
    sent.dispatched = true
    sent.phase = .unknown
    try await journal.update(sent)
    let cold = SensitiveSettingsJournal(root: try ApplicationSupportRoot.temporaryForTesting(root))
    #expect(try await cold.pending(owner: owner.id) == sent)
    #expect(await cold.canReconcile(sent))
    await #expect(throws: SensitiveSettingsJournalError.changed) {
      try await cold.releaseUndispatched(receipt)
    }
    #expect(try await cold.pending(owner: owner.id) == sent)
    try await cold.finish(sent)
    #expect(try await cold.pending(owner: owner.id) == nil)
  }
  @Test func provenZeroDispatchClaimCanBeReleasedUsingItsOriginalOwnerAfterSessionChanges()
    async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let journal = SensitiveSettingsJournal(
      root: try ApplicationSupportRoot.temporaryForTesting(root))
    let receipt = SensitiveSettingsAttempt(owner: owner, desired: true)
    try await journal.begin(receipt)
    let different = SensitiveSettingsAttempt(
      owner: AccountRef(id: owner.id, sessionGeneration: 2), desired: true)
    await #expect(throws: SensitiveSettingsJournalError.changed) {
      try await journal.releaseUndispatched(different)
    }
    try await journal.releaseUndispatched(receipt)
    #expect(try await journal.pending(owner: owner.id) == nil)
  }
  @Test(arguments: [1, 2]) func initialOrACKPersistenceFailureKeepsTheLastDurableReceipt(
    _ failureCall: Int
  ) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let count = Mutex(0)
    let journal = SensitiveSettingsJournal(
      root: try ApplicationSupportRoot.temporaryForTesting(root),
      write: { data, url in
        let call = count.withLock {
          $0 += 1
          return $0
        }
        if call == failureCall { throw CocoaError(.fileWriteNoPermission) }
        try AtomicCacheFile.writeStage(data, url)
      })
    let receipt = SensitiveSettingsAttempt(owner: owner, desired: true)
    if failureCall == 1 {
      await #expect(throws: (any Error).self) { try await journal.begin(receipt) }
      #expect(try await journal.pending(owner: owner.id) == nil)
    } else {
      try await journal.begin(receipt)
      var sent = receipt
      sent.dispatched = true
      sent.phase = .acknowledged
      await #expect(throws: (any Error).self) { try await journal.update(sent) }
      #expect(
        try await SensitiveSettingsJournal(
          root: try ApplicationSupportRoot.temporaryForTesting(root)
        )
        .pending(owner: owner.id) == receipt)
    }
  }
}
