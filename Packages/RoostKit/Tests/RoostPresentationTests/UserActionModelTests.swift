import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import RoostTestSupport
import Testing

@testable import RoostUI

private actor HeldUserActions: UserActionPerforming {
  private var waiting: CheckedContinuation<Void, Never>?
  private(set) var writes = 0
  private(set) var reads = 0
  func change(_ action: UserAction, user: UserIdentity, owner: AccountRef) async throws
    -> UserActionResult
  {
    writes += 1
    await withCheckedContinuation { waiting = $0 }
    throw UserActionError.unconfirmed
  }
  func refresh(user: UserIdentity, owner: AccountRef) -> UserActionResult {
    reads += 1
    var value = UserRelationship(account: owner.id, user: user)
    value.fields = [.muted: true, .blocked: false]
    return UserActionResult(relationship: value, cacheSaved: true)
  }
  func finish() {
    waiting?.resume()
    waiting = nil
  }
}

@MainActor @Suite(.timeLimit(.minutes(1))) struct UserActionModelTests {
  private let owner = AccountRef(id: AccountID(userID: "synthetic-owner"), sessionGeneration: 1)
  private func row(_ id: String, muted: Bool? = false) -> UserRowModel {
    UserRowModel(
      id: UserIdentity(userID: id), name: "Synthetic", username: nil, avatar: nil,
      bio: nil, followers: nil, following: nil, available: true, muted: muted, blocked: false)
  }
  @Test func uncertainWriteRequiresReadAndDuplicateTapsDoNotResend() async throws {
    let held = HeldUserActions()
    let model = UserActionModel(performer: held)
    let row = row("synthetic-target")
    let target = FollowTarget(owner: owner, user: row.id)
    model.change(.mute, user: row, owner: owner)
    model.change(.block, user: row, owner: owner)
    for _ in 0..<200 where await held.writes == 0 { await Task.yield() }
    #expect(await held.writes == 1)
    await held.finish()
    for _ in 0..<200 where model.pending.contains(target) { await Task.yield() }
    #expect(model.uncertain.contains(target))
    model.change(.mute, user: row, owner: owner)
    #expect(await held.writes == 1)
    model.refresh(user: row, owner: owner)
    for _ in 0..<200 where model.pending.contains(target) { await Task.yield() }
    #expect(await held.reads == 1)
    #expect(await held.writes == 1)
    #expect(!model.uncertain.contains(target))
  }
  @Test func ownAccountAndUnknownStateDoNotGuessAWrite() async {
    let held = HeldUserActions()
    let model = UserActionModel(performer: held)
    model.change(.block, user: row(owner.id.userID), owner: owner)
    model.change(.mute, user: row("synthetic-target", muted: nil), owner: owner)
    await Task.yield()
    #expect(await held.writes == 0)
    #expect(model.pending.isEmpty)
    #expect(!UserActionModel(performer: nil).available)
  }

  @Test func automaticActivationUsesKnownFieldsAndCoalescesRebuiltHeaders() async throws {
    let source = CountingUserActions()
    let model = UserActionModel(performer: source)
    let cancelledHeader = Task {
      model.refreshIfNeeded(user: row("SYNTHETIC-cancelled", muted: nil), owner: owner)
      #expect(model.pending.isEmpty)
    }
    cancelledHeader.cancel()
    await cancelledHeader.value
    var known = row("SYNTHETIC-known")
    known.followed = true
    model.refreshIfNeeded(user: known, owner: owner)
    var staleKnown = known
    staleKnown.followed = nil
    model.refreshIfNeeded(user: staleKnown, owner: owner)
    #expect(await source.reads.isEmpty)

    let partial = row("SYNTHETIC-partial", muted: nil)
    let target = FollowTarget(owner: owner, user: partial.id)
    let release = TestSuspension()
    await source.configure(gate: release)
    model.refreshIfNeeded(user: partial, owner: owner)
    _ = try await source.entered.next()
    for _ in 0..<5 { model.refreshIfNeeded(user: partial, owner: owner) }
    #expect(await source.reads == [target])
    release.release()
    try await waitForObservation { !model.pending.contains(target) }
    // Each value stands for an older row retained by a different section or recreated header.
    for _ in 0..<5 { model.refreshIfNeeded(user: partial, owner: owner) }
    #expect(model.pending.isEmpty && !model.needsRefresh(user: partial, owner: owner))
    #expect(await source.reads == [target])
  }

  @Test(arguments: [(RelationshipField.following, false), (.muted, true), (.blocked, true)])
  func anIncompleteAutomaticReadCanRetryWithoutTreatingMissingFieldsAsKnown(
    _ sample: (RelationshipField, Bool)
  )
    async throws
  {
    let source = CountingUserActions()
    await source.configure(missing: sample.0)
    let model = UserActionModel(performer: source)
    let partial = row("SYNTHETIC-partial", muted: nil)
    let target = FollowTarget(owner: owner, user: partial.id)
    model.refreshIfNeeded(user: partial, owner: owner)
    try await waitForObservation { !model.pending.contains(target) }
    #expect(model.uncertain.contains(target) == sample.1)
    #expect(model.needsRefresh(user: partial, owner: owner))
    #expect(await source.reads == [target])
    await source.configure()
    model.refreshIfNeeded(user: partial, owner: owner)
    try await waitForObservation { !model.pending.contains(target) }
    for _ in 0..<5 { model.refreshIfNeeded(user: partial, owner: owner) }
    #expect(!model.uncertain.contains(target) && model.pending.isEmpty)
    #expect(await source.reads == [target, target])
  }

  @Test func failedAutomaticReadKeepsExplicitRetryAndThenStopsRepeating() async throws {
    let source = CountingUserActions()
    await source.configure(failing: true)
    let model = UserActionModel(performer: source)
    let partial = row("SYNTHETIC-failure", muted: nil)
    let target = FollowTarget(owner: owner, user: partial.id)
    model.refreshIfNeeded(user: partial, owner: owner)
    try await waitForObservation { !model.pending.contains(target) }
    #expect(model.uncertain.contains(target))
    await source.configure()
    model.refresh(user: partial, owner: owner)
    try await waitForObservation { !model.pending.contains(target) }
    for _ in 0..<5 { model.refreshIfNeeded(user: partial, owner: owner) }
    #expect(!model.uncertain.contains(target) && model.pending.isEmpty)
    #expect(await source.reads == [target, target])
  }

  @Test func successfulAutomaticReadsAreScopedByAccountSessionAndTarget() async throws {
    let source = CountingUserActions()
    let model = UserActionModel(performer: source)
    let partial = row("SYNTHETIC-partial", muted: nil)
    let owners = [
      owner, AccountRef(id: AccountID(userID: "SYNTHETIC-other"), sessionGeneration: 1),
      AccountRef(id: owner.id, sessionGeneration: 2),
    ]
    for owner in owners {
      model.refreshIfNeeded(user: partial, owner: owner)
      try await waitForObservation { model.pending.isEmpty }
    }
    let other = row("SYNTHETIC-other-target", muted: nil)
    model.refreshIfNeeded(user: other, owner: owner)
    try await waitForObservation { model.pending.isEmpty }
    for owner in owners { model.refreshIfNeeded(user: partial, owner: owner) }
    model.refreshIfNeeded(user: other, owner: owner)
    #expect(model.pending.isEmpty)
    #expect(await source.reads.count == 4)
    #expect(Set(await source.reads).count == 4)
  }

  @Test func anUnknownWriteInvalidatesKnownFieldsBeforeAutomaticRecovery() async throws {
    let source = CountingUserActions()
    let model = UserActionModel(performer: source)
    var known = row("SYNTHETIC-known")
    known.followed = true
    let target = FollowTarget(owner: owner, user: known.id)
    model.refreshIfNeeded(user: known, owner: owner)
    #expect(await source.reads.isEmpty)
    model.change(.mute, user: known, owner: owner)
    try await waitForObservation { model.pending.isEmpty }
    #expect(model.uncertain.contains(target))
    model.refreshIfNeeded(user: known, owner: owner)
    try await waitForObservation { model.pending.isEmpty }
    model.refreshIfNeeded(user: known, owner: owner)
    #expect(!model.uncertain.contains(target) && model.pending.isEmpty)
    #expect(await source.reads == [target])
    #expect(await source.writes == 1)
  }
}

private actor CountingUserActions: UserActionPerforming {
  let entered = TestEvents<FollowTarget>()
  private(set) var reads: [FollowTarget] = []
  private(set) var writes = 0
  private var missing: RelationshipField?
  private var failing = false
  private var gate: TestSuspension?
  func configure(
    missing: RelationshipField? = nil, failing: Bool = false, gate: TestSuspension? = nil
  ) {
    self.missing = missing
    self.failing = failing
    self.gate = gate
  }
  func refresh(user: UserIdentity, owner: AccountRef) async throws -> UserActionResult {
    let target = FollowTarget(owner: owner, user: user)
    reads.append(target)
    var value = UserRelationship(account: owner.id, user: user)
    value.fields = [.following: true, .muted: false, .blocked: false]
    if let missing { value.fields[missing] = nil }
    let failing = self.failing
    entered.send(target)
    try await gate?.wait()
    if failing { throw UserActionError.unconfirmed }
    return UserActionResult(relationship: value, cacheSaved: true)
  }
  func change(_ action: UserAction, user: UserIdentity, owner: AccountRef) throws
    -> UserActionResult
  {
    writes += 1
    throw UserActionError.unconfirmed
  }
}
