import Foundation
import RoostCredentials
import RoostDomain
import RoostIdentity
import RoostPersistence
import RoostPlatform
import Testing

@testable import RoostComposition

struct ReadingEnvironmentIsolationRegressionTests {
  /// Guards re-login isolation across reading history, media layout locks, and timeline store:
  /// - `ReadingHistoryStore.retainAccounts([])` preserves gen 3 history AND keeps retired gen 2
  ///   blocked from deleting gen 3 history.
  /// - `TimelineStore.removeAccountIfNotActive` preserves an active re-logged-in binding, and
  ///   standalone `TimelineStore()` rejects retired and older generations (including
  ///   `UInt64.max`).
  /// - `MediaLayoutLockStore` wipes pre-removal 120x90 ratios on removal + immediate re-login.
  @Test @MainActor
  func reloginIsolationGuardsForHistoryMediaAndTimelineStore() async throws {
    let fixture = try await AssemblyFixture.make()
    defer { fixture.clean() }
    try await fixture.synchronize()
    let genBefore = try fixture.currentOwner()
    let oldMediaURL = "https://pbs.twimg.com/media/old_gen_120x90.jpg"
    let newMediaURL = "https://pbs.twimg.com/media/new_gen_160x90.jpg"
    _ = try await fixture.environment.core.mediaLayouts.record(
      width: 120, height: 90, for: oldMediaURL, owner: genBefore)
    #expect(
      await fixture.environment.core.mediaLayouts.aspectRatio(
        for: oldMediaURL, account: genBefore.id) != nil)

    // Remove and immediately re-login same AccountID.
    try await fixture.service.remove(genBefore.id)
    try await AssemblyFixture.signIn(
      genBefore.id.userID, service: fixture.service, contexts: fixture.contexts)
    let genAfter = try #require(
      fixture.service.current?.accounts.first(where: { $0.id == genBefore.id })?.reference)
    #expect(genAfter.sessionGeneration > genBefore.sessionGeneration)

    // Write a new reading history entry via a separate file-backed store scenario (and also test
    // directly on the old worker after `retainAccounts([])`): first deliver `retainAccounts([])`
    // to the OLD history worker, verify gen 2 is STILL rejected while gen 3 can write & read, and
    // verify a second `retainAccounts([])` still preserves gen 3's entry and rejects gen 2 delete!
    let now = Date()
    try await fixture.environment.core.history.retainAccounts([])
    await #expect(throws: ReadingHistoryError.superseded) {
      try await fixture.environment.core.history.delete(nil, owner: genBefore)
    }
    let histQuery = QueryIdentity(account: genAfter.id, timeline: .home)
    let obs = SeenObservation(
      owner: genAfter,
      occurrence: OccurrenceIdentity(
        entry: EntryIdentity(query: histQuery, entryID: "p-r14-hist"),
        post: PostIdentity(provider: genAfter.id.provider, postID: "p-r14-hist"),
        sortIndex: "1"),
      observedAt: now)
    let hTicket = try #require(
      try await fixture.environment.core.history.ticket(owner: genAfter, startedAt: now))
    let hReceipt = try await fixture.environment.core.seen.observe(obs)
    try await fixture.environment.core.history.record(
      obs, receipt: hReceipt,
      content: ReadingHistoryContent(
        text: "gen3-history-body", authorName: nil, authorHandle: nil, kinds: [.text]),
      ticket: hTicket)

    // Deliver another stale empty `retainAccounts([])` -> gen 2 delete MUST STILL throw
    // `.superseded`, and gen 3's history entry MUST survive!
    try await fixture.environment.core.history.retainAccounts([])
    await #expect(throws: ReadingHistoryError.superseded) {
      try await fixture.environment.core.history.delete(nil, owner: genBefore)
    }
    let entries = try await fixture.environment.core.history.read(owner: genAfter, now: now).entries
    #expect(entries.count == 1)
    #expect(entries.first?.content?.text == "gen3-history-body")

    // MediaLayoutLockStore: old 120x90 MUST be gone (both warm & cold) while new 160x90 persists.
    _ = try await fixture.environment.core.mediaLayouts.record(
      width: 160, height: 90, for: newMediaURL, owner: genAfter)
    await fixture.environment.core.mediaLayouts.flush()
    #expect(
      await fixture.environment.core.mediaLayouts.aspectRatio(
        for: oldMediaURL, account: genAfter.id) == nil)
    let coldMedia = MediaLayoutLockStore(root: fixture.base.appendingPathComponent("cache"))
    #expect(await coldMedia.aspectRatio(for: oldMediaURL, account: genAfter.id) == nil)
    let newRatio = try #require(
      await coldMedia.aspectRatio(for: newMediaURL, account: genAfter.id))
    #expect(abs(newRatio - (160.0 / 90.0)) < 0.0001)

    // Shared-authority TimelineStore: `removeAccountIfNotActive` preserves an active gen 3 binding.
    let activeQuery = QueryIdentity(account: genAfter.id, timeline: .home)
    let activeBinding = try await fixture.environment.core.store.bind(
      slotID: UUID(), query: activeQuery, account: genAfter)
    await fixture.environment.core.store.removeAccountIfNotActive(genAfter.id)
    _ = try await fixture.environment.core.store.snapshot(activeBinding)

    // 3. P2: Standalone `TimelineStore()` rejects `== retired` generations across bind,
    // beginEntityLookup, synchronizeAccount, and applyPostDeletion, allows re-binding within an
    // active unretired generation, and handles `UInt64.max` without overflow.
    let saID = AccountID(userID: "100399")
    let saQuery = QueryIdentity(account: saID, timeline: .home)
    let saPost = PostIdentity(provider: saID.provider, postID: "p-sa-retired")
    let g1 = AccountRef(id: saID, sessionGeneration: 1)
    let g2 = AccountRef(id: saID, sessionGeneration: 2)
    let g3 = AccountRef(id: saID, sessionGeneration: 3)
    let gMax = AccountRef(id: saID, sessionGeneration: UInt64.max)
    let store1 = TimelineStore()
    await store1.synchronizeAccount(g1)
    await store1.synchronizeAccount(g2)
    await store1.removeAccount(saID)
    // Generations below the retired one stay rejected too.
    await #expect(throws: OwnershipError.superseded) {
      _ = try await store1.bind(slotID: UUID(), query: saQuery, account: g1)
    }
    await #expect(throws: OwnershipError.superseded) {
      _ = try await store1.beginEntityLookup(query: saQuery, account: g1)
    }
    await #expect(throws: OwnershipError.superseded) {
      try await store1.applyPostDeletion(saPost, account: g1)
    }
    await #expect(throws: OwnershipError.superseded) {
      _ = try await store1.bind(slotID: UUID(), query: saQuery, account: g2)
    }
    await #expect(throws: OwnershipError.superseded) {
      _ = try await store1.beginEntityLookup(query: saQuery, account: g2)
    }
    await store1.synchronizeAccount(g2)
    await #expect(throws: OwnershipError.superseded) {
      try await store1.applyPostDeletion(saPost, account: g2)
    }
    let b3a = try await store1.bind(slotID: UUID(), query: saQuery, account: g3)
    let b3b = try await store1.bind(slotID: UUID(), query: saQuery, account: g3)
    #expect(try await store1.snapshot(b3a).deletedPosts.isEmpty)
    #expect(try await store1.snapshot(b3b).deletedPosts.isEmpty)
    await store1.synchronizeAccount(gMax)
    await store1.removeAccount(saID)
    await #expect(throws: OwnershipError.superseded) {
      _ = try await store1.bind(slotID: UUID(), query: saQuery, account: gMax)
    }
  }
}
