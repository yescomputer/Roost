import Foundation
import RoostDomain
import RoostIdentity
import RoostPersistence
import RoostPlatform
import RoostProtocol
import Testing

@MainActor @Suite(.serialized) struct UnsentStartupIsolationTests {
  @Test(arguments: [false, true])
  func format16RecoveryKeepsSavedSelectionAndDoesNotInventAMissingSelection(_ selected: Bool)
    async throws
  {
    let s = try await UnsentTestSystem.make(disk: true)
    defer { s.close() }
    let draft = try await s.draft()
    var receipt = UnsentPublication(
      owner: s.owner, draftID: draft.id, operation: .createDraft,
      content: .text(draft.text), baselineIDs: [])
    receipt.phase = .unknown
    receipt.dispatched = true
    _ = try await s.journal.begin(receipt, draft: draft, owner: s.owner)
    // Only this synthetic fixture changes its pointer. A live diagnostic must never do this.
    if !selected { try s.pointer.write(nil) }
    let cold = try await s.coldRestart()
    #expect(cold.accounts.current?.accounts.count == 1)
    #expect(cold.accounts.current?.accounts.first?.status == .ready)
    #expect(cold.accounts.restoreFailures.isEmpty)
    #expect(cold.accounts.current?.activeAccount == (selected ? s.owner.id : nil))
    #expect(cold.accounts.restoreReport().accounts.first?.active == selected)
    #expect(try await cold.drafts.drafts(owner: cold.owner).drafts.first?.unsent == receipt)
    let counts = await s.transport.counts()
    #expect(counts.reads == 0 && counts.writes == 0)
  }
}
