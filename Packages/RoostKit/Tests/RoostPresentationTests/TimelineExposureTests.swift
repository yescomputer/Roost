import Foundation
import RoostDomain
import RoostIdentity
import RoostPersistence
import RoostProtocol
import Testing

@testable import RoostUI

struct TimelineExposureTests {
  private let owner = AccountRef(id: AccountID(userID: "fixture"), sessionGeneration: 1)
  private func occurrence(_ id: String) -> OccurrenceIdentity {
    OccurrenceIdentity(
      entry: EntryIdentity(query: QueryIdentity(account: owner.id, timeline: .home), entryID: id),
      post: PostIdentity(postID: id), sortIndex: "opaque")
  }
  @Test @MainActor func obscuredPagesDoNotObserveUntilTheyAreActiveAgain() async throws {
    let store = try SeenStore(persistence: await PersistenceActor.open(inMemory: true))
    let controller = TimelineExposure(owner: owner, store: store, minimumDuration: .zero)
    let slot = UUID()
    controller.setActive(false)
    controller.visibility(true, slot: slot, occurrence: occurrence("A"))
    #expect(try await store.snapshot(owner: owner).occurrences.isEmpty)
    controller.setActive(true)
    controller.visibility(false, slot: slot, occurrence: occurrence("A"))
    await controller.finish()?.value
    #expect(try await store.snapshot(owner: owner).occurrences.map(\.identity.post.postID) == ["A"])
    #expect(try await store.snapshot(owner: owner).occurrences.first?.exposures == 1)
  }
  @Test @MainActor func reusedSlotsPreserveNewOccurrenceAndDrainInObservationOrder() async throws {
    let store = try SeenStore(persistence: await PersistenceActor.open(inMemory: true))
    let controller = TimelineExposure(owner: owner, store: store, minimumDuration: .zero)
    let slot = UUID()
    controller.visibility(true, slot: slot, occurrence: occurrence("A"))
    controller.visibility(true, slot: slot, occurrence: occurrence("B"))
    controller.end(slot: slot, occurrence: occurrence("A"))
    controller.setActive(false)
    await controller.finish()?.value
    let values = try await store.snapshot(owner: owner).occurrences
    #expect(values.map(\.identity.post.postID) == ["B", "A"])
    #expect(values.map(\.observationOrder) == [2, 1])
    controller.visibility(true, slot: slot, occurrence: occurrence("C"))
    #expect(try await store.snapshot(owner: owner).occurrences.count == 2)
  }
  @Test @MainActor func exposuresSaveNormalizedSummariesAndTombstonesRemoveTheirSearchBody()
    async throws
  {
    let seen = try SeenStore(persistence: await PersistenceActor.open(inMemory: true))
    let timelines = TimelineStore()
    let query = QueryIdentity(account: owner.id, timeline: .home)
    let binding = try await timelines.bind(slotID: UUID(), query: query, account: owner)
    let identity = occurrence("A")
    let row = PostRowModel(
      id: identity.post, owner: owner, revision: 1, author: nil,
      text: AttributedString("梧桐 🦜"), createdAt: nil, counts: [:],
      media: [
        Media(
          id: .remote("photo"), kind: .image, previewURL: nil, alt: nil, width: nil, height: nil,
          durationMilliseconds: nil, variants: []),
        Media(
          id: .remote("video"), kind: .video, previewURL: nil, alt: nil, width: nil, height: nil,
          durationMilliseconds: nil, variants: []),
      ], quote: nil, repostedBy: nil, article: nil, available: true)
    let controller = TimelineExposure(owner: owner, store: seen, minimumDuration: .zero)
    controller.update(
      TimelineExposureSnapshot(
        rows: [
          TimelineEntryRow(
            id: identity.entry, pinned: false,
            children: [TimelineChildRow(id: "A", content: .post(row))], occurrences: [identity])
        ], snapshot: try await timelines.snapshot(binding)))
    controller.visibility(true, slot: UUID(), occurrence: identity)
    await controller.finish()?.value
    let page = try await seen.readingHistory.read(
      owner: owner, query: .init(text: "梧桐", kind: .video))
    #expect(page.entries.first?.content?.kinds == [.photo, .video])
    let ticket = try await timelines.begin(.refresh, binding: binding)
    try await timelines.commit(
      NormalizedBatch(
        entities: EntityDelta(),
        patch: TimelinePatch(
          query: query, direction: .refresh,
          instructions: [
            .add([
              TimelineEntry(
                id: identity.entry, sortIndex: "opaque",
                content: .item(.post(.tombstone(identity.post, text: "unavailable"), repost: nil)))
            ])
          ], cursors: [:]), issues: []), ticket: ticket,
      lease: RequestLease(
        credential: CredentialRef(account: owner, audience: .xWeb, mode: .cookie, revision: 1),
        queryGeneration: ticket.generation))
    let changed = TimelineExposure(owner: owner, store: seen)
    changed.update(
      TimelineExposureSnapshot(rows: [], snapshot: try await timelines.snapshot(binding)))
    await changed.finish()?.value
    #expect(try await seen.readingHistory.read(owner: owner).entries.first?.status == .unavailable)
    #expect(
      try await seen.readingHistory.read(owner: owner, query: .init(text: "梧桐")).entries.isEmpty)
  }
}
