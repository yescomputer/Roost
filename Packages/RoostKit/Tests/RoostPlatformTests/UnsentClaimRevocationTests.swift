import Foundation
import RoostDomain
import RoostIdentity
import RoostPersistence
import RoostProtocol
import Testing

@MainActor struct UnsentClaimRevocationTests {
  @Test func sourceRevocationRequiresTheExactCE03AttemptItCaptured() async throws {
    let s = try await UnsentTestSystem.make(disk: true)
    defer { s.close() }
    let draft = try await s.draft()
    let outer = UnsentPublication(
      owner: s.owner, draftID: draft.id, operation: .publishDraft("SYNTHETIC-source"),
      content: .text(draft.text), baselineIDs: nil, auxiliary: true)
    let claimed = try await s.journal.begin(outer, draft: draft, owner: s.owner)
    let inner = try await s.drafts.beginPublication(
      claimed, owner: s.owner, unsentAttempt: outer.id)
    let owner = try await s.loginAgain()
    await #expect(throws: (any Error).self) {
      try await s.journal.releaseUndispatched(outer, owner: s.owner)
    }
    await #expect(throws: (any Error).self) {
      try await s.journal.releaseUndispatched(outer, owner: s.owner, publicationAttempt: UUID())
    }
    #expect(try await s.drafts.publication(for: draft.id, owner: owner)?.attempt == inner.attempt)
    let ready = try await s.journal.releaseUndispatched(
      outer, owner: s.owner, publicationAttempt: inner.attempt)
    #expect(ready.unsent?.phase == .ready && ready.unsent?.dispatched == false)
    #expect(try await s.drafts.publication(for: draft.id, owner: owner) == nil)
    #expect(await s.transport.counts().writes == 0)
  }
  @Test func originalCapabilityCannotRevokeNewClaimOrAcknowledgedAttempt() async throws {
    let s = try await UnsentTestSystem.make(disk: true)
    defer { s.close() }
    let d = try await s.draft()
    let old = UnsentPublication(
      owner: s.owner, draftID: d.id, operation: .createDraft, content: .text(d.text),
      baselineIDs: [])
    _ = try await s.journal.begin(old, draft: d, owner: s.owner)
    let owner = try await s.loginAgain()
    await #expect(throws: (any Error).self) {
      try await s.journal.releaseUndispatched(old, owner: owner)
    }
    let unlocked = try await s.journal.releaseUndispatched(old, owner: s.owner)
    let next = UnsentPublication(
      owner: owner, draftID: d.id, operation: .createDraft, content: .text(d.text), baselineIDs: [])
    let claimed = try await s.journal.begin(next, draft: unlocked, owner: owner)
    await #expect(throws: (any Error).self) {
      try await s.journal.releaseUndispatched(old, owner: s.owner)
    }
    #expect(try await s.drafts.drafts(owner: owner).drafts.first == claimed)
    let wrongLease = UnsentPublication(
      id: next.id, owner: s.owner, draftID: d.id, operation: .createDraft,
      content: .text(d.text), baselineIDs: [])
    await #expect(throws: (any Error).self) {
      try await s.journal.releaseUndispatched(wrongLease, owner: s.owner)
    }
    let wrongIntent = UnsentPublication(
      id: next.id, owner: owner, draftID: d.id, operation: .createDraft,
      content: .text("SYNTHETIC different"), baselineIDs: [])
    await #expect(throws: (any Error).self) {
      try await s.journal.releaseUndispatched(wrongIntent, owner: owner)
    }
    var acknowledged = next
    acknowledged.phase = .acknowledged
    acknowledged.dispatched = true
    acknowledged.remoteID = "SYNTHETIC-created"
    let saved = try await s.journal.update(acknowledged, owner: owner)
    await #expect(throws: (any Error).self) {
      try await s.journal.releaseUndispatched(next, owner: owner)
    }
    await #expect(throws: (any Error).self) {
      try await s.journal.releaseUndispatched(acknowledged, owner: owner)
    }
    #expect(try await s.drafts.drafts(owner: owner).drafts.first == saved)
  }
}
