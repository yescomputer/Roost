import Foundation
import RoostIdentity
import RoostProtocol
import Testing

@testable import RoostDomain

struct ListProjectionTests {
  @Test func unrelatedDiscoveryModuleKeepsItsTitleAndDirectoryTarget() {
    let query = QueryIdentity(account: AccountID(userID: "SYNTHETIC-reader"), timeline: .explore)
    var module = TimelineEntry(
      id: EntryIdentity(query: query, entryID: "SYNTHETIC-suggestions"), sortIndex: "1",
      content: .module([
        TimelineModuleItem(
          id: "SYNTHETIC-user", content: .user(UserIdentity(userID: "SYNTHETIC-author")))
      ]))
    module.moduleTitle = "SYNTHETIC Suggested people"
    module.connectsPeople = true
    #expect(ListTimelineProjection.entries([module], deleted: [], updated: [:]) == [module])
    #expect(
      ListTimelineProjection.entries([module], deleted: ["SYNTHETIC-list"], updated: [:]) == [
        module
      ])
  }
  private let owner = AccountRef(id: AccountID(userID: "list-owner"), sessionGeneration: 1)
  private func summary(_ name: String) -> ListSummary {
    ListSummary(id: "list", name: name, isPrivate: true, memberCount: 1, ownerID: owner.id.userID)
  }
  private func batch(_ query: QueryIdentity, _ list: ListSummary) -> NormalizedBatch {
    let row = TimelineEntry(
      id: EntryIdentity(query: query, entryID: "list-occurrence"), sortIndex: "9",
      content: .item(.list(list)))
    return NormalizedBatch(
      entities: EntityDelta(),
      patch: TimelinePatch(
        query: query, direction: .refresh,
        instructions: [.clear, .add([row])],
        cursors: [.bottom: .value(TimelineCursor(token: "opaque"))]), issues: [])
  }
  private func commit(_ batch: NormalizedBatch, store: TimelineStore, ticket: TimelineLoadTicket)
    async throws
  {
    try await store.commit(
      batch, ticket: ticket,
      lease: RequestLease(
        credential: CredentialRef(
          account: ticket.binding.account, audience: .xWeb, mode: .cookie, revision: 1),
        queryGeneration: ticket.generation))
  }
  @Test func staleReadCannotUndoConfirmedMetadataButNewReadCanAndOtherAccountStaysIndependent()
    async throws
  {
    let store = TimelineStore()
    let query = QueryIdentity(account: owner.id, timeline: .lists)
    let binding = try await store.bind(slotID: UUID(), query: query, account: owner)
    let oldRead = try await store.begin(.refresh, binding: binding)
    try await store.applyListSummary(summary("New"), account: owner)
    try await commit(batch(query, summary("Old")), store: store, ticket: oldRead)
    #expect(
      try await store.snapshot(binding).state.entries.first?.content == .item(.list(summary("New")))
    )
    let fresh = try await store.begin(.refresh, binding: binding)
    try await commit(batch(query, summary("Latest")), store: store, ticket: fresh)
    #expect(
      try await store.snapshot(binding).state.entries.first?.content
        == .item(.list(summary("Latest"))))
    let other = AccountRef(id: AccountID(userID: "other"), sessionGeneration: 1)
    let otherQuery = QueryIdentity(account: other.id, timeline: .lists)
    let otherBinding = try await store.bind(slotID: UUID(), query: otherQuery, account: other)
    let otherRead = try await store.begin(.refresh, binding: otherBinding)
    try await commit(batch(otherQuery, summary("Other view")), store: store, ticket: otherRead)
    try await store.applyListDeletion("list", account: owner)
    #expect(try await store.snapshot(binding).state.entries.isEmpty)
    #expect(try await store.snapshot(otherBinding).state.entries.count == 1)
  }
  @Test func confirmedDeletionSuppressesLateReadsAndColdCacheReplay() async throws {
    let store = TimelineStore()
    let query = QueryIdentity(account: owner.id, timeline: .list, owner: "list")
    let binding = try await store.bind(slotID: UUID(), query: query, account: owner)
    let pending = try await store.begin(.refresh, binding: binding)
    try await store.applyListDeletion("list", account: owner)
    try await commit(batch(query, summary("Stale")), store: store, ticket: pending)
    let snapshot = try await store.snapshot(binding)
    #expect(snapshot.state.entries.isEmpty && snapshot.state.cursors.isEmpty)
    #expect(snapshot.state.loads[.append] == .exhausted && snapshot.deletedLists == ["list"])
    let archive = try await store.archive(binding)
    let cold = TimelineStore()
    let reopened = try await cold.bind(slotID: UUID(), query: query, account: owner)
    try await cold.replay(archive, ticket: cold.beginReplay(reopened))
    let next = try await cold.begin(.refresh, binding: reopened)
    try await commit(batch(query, summary("Still stale")), store: cold, ticket: next)
    #expect(try await cold.snapshot(reopened).state.entries.isEmpty)
    await #expect(throws: ListManagementError.notOwner) {
      try await cold.applyListSummary(summary("Restore"), account: owner)
    }
  }
}
