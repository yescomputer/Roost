import Foundation
import RoostApplication
import RoostDomain
import RoostIdentity
import RoostPersistence
import RoostText
import Testing
@testable import RoostUI

@Suite struct HomeReadingPositionRegressionTests {
  private let account = AccountRef(id: AccountID(userID: "fixture-account"), sessionGeneration: 1)

  @Test(.timeLimit(.minutes(1))) @MainActor
  func rapidHomeSegmentSwitchPreservesEachFeedAnchorAcrossPendingCorrectionAndColdRestart()
    async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root)
    let forYouQuery = QueryIdentity(account: account.id, timeline: .home, sort: "ranked")
    let followingQuery = QueryIdentity(account: account.id, timeline: .home, sort: "latest")

    func seedFeed(_ store: TimelineStore, query: QueryIdentity, prefix: String, count: Int)
      async throws
    {
      let binding = try await store.bind(slotID: UUID(), query: query, account: account)
      let ticket = try await store.begin(.refresh, binding: binding)
      var posts: [PostPatch] = []
      var entries: [TimelineEntry] = []
      for i in 0..<count {
        let postID = PostIdentity(postID: "\(prefix)-post-\(i)")
        var patch = PostPatch(id: postID)
        patch.content = .value(
          .plain(
            TextDocument(
              rawText: "\(prefix) item \(i)", textRevision: "\(prefix)-\(i)", indexUnit: .utf16)))
        posts.append(patch)
        entries.append(
          TimelineEntry(
            id: EntryIdentity(query: query, entryID: "\(prefix)-entry-\(i)"),
            sortIndex: String(1000 - i),
            content: .item(.post(.present(postID), repost: nil))))
      }
      var delta = EntityDelta()
      delta.posts = posts
      try await store.commit(
        NormalizedBatch(
          entities: delta,
          patch: TimelinePatch(
            query: query, direction: .refresh, instructions: [.clear, .add(entries)]), issues: []),
        ticket: ticket,
        lease: RequestLease(
          credential: CredentialRef(account: account, audience: .xWeb, mode: .cookie, revision: 1),
          queryGeneration: ticket.generation))
      let writeTicket = try await cache.prepareWrite(query: binding.query, owner: binding.account)
      try await cache.write(store.archive(binding), ticket: writeTicket)
      await store.unbind(binding)
    }

    let seeder = TimelineStore()
    try await seedFeed(seeder, query: forYouQuery, prefix: "fy", count: 20)
    try await seedFeed(seeder, query: followingQuery, prefix: "fl", count: 20)

    let liveStore = TimelineStore()
    let reader = TimelineReader(
      store: liveStore, cache: cache, source: UnconfiguredTimelineDataSource())
    let model = TimelinePageModel()

    // Scroll For You to fy-entry-8 at offset 37.
    model.start(query: forYouQuery, account: account, reader: reader, refresh: false)
    try await waitFor(model) { model.rows.count == 20 }
    let fyTarget = model.rows[8].id
    model.visibleEntries([fyTarget, model.rows[9].id], renderingID: model.renderingID)
    model.recordContentPosition(fyTarget, y: 400, renderingID: model.renderingID)
    model.recordScrollOffset(437, renderingID: model.renderingID, normalizedOffset: 437)

    // Switch to Following and scroll to fl-entry-5 at offset 21.
    model.start(query: followingQuery, account: account, reader: reader, refresh: false)
    try await waitFor(model) { model.rows.first?.id.entryID == "fl-entry-0" }
    let flTarget = model.rows[5].id
    model.visibleEntries([flTarget, model.rows[6].id], renderingID: model.renderingID)
    model.recordContentPosition(flTarget, y: 250, renderingID: model.renderingID)
    model.recordScrollOffset(271, renderingID: model.renderingID, normalizedOffset: 271)

    // Rapid round-trip: switch back to For You, simulate transient row-0 visibility while
    // pending correction is still in flight, then switch away immediately to Following and back.
    model.start(query: forYouQuery, account: account, reader: reader, refresh: false)
    try await waitFor(model) { model.rows.first?.id.entryID == "fy-entry-0" }
    #expect(model.state?.viewport == ViewportAnchor(entryID: "fy-entry-8", offset: 37))
    model.setPendingViewportCorrection(
      ViewportAnchor(entryID: "fy-entry-8", offset: 37), renderingID: model.renderingID)
    model.visibleEntries([model.rows[0].id], renderingID: model.renderingID)
    model.recordContentPosition(model.rows[0].id, y: 0, renderingID: model.renderingID)
    model.recordScrollOffset(0, renderingID: model.renderingID, normalizedOffset: 0)
    #expect(model.currentViewport == ViewportAnchor(entryID: "fy-entry-8", offset: 37))

    // The correction lands but the scroll view reports no new visible rows, so row 0 still
    // reads as visible. The row the correction put in place stays the reading position and
    // follows small scrolls until the scroll view reports other rows.
    model.recordContentPosition(fyTarget, y: 400, renderingID: model.renderingID)
    model.recordScrollOffset(437, renderingID: model.renderingID, normalizedOffset: 437)
    model.setPendingViewportCorrection(nil, renderingID: model.renderingID)
    model.settleViewport(
      ViewportAnchor(entryID: "fy-entry-8", offset: 37), scrollOffset: 437,
      renderingID: model.renderingID)
    #expect(model.currentViewport == ViewportAnchor(entryID: "fy-entry-8", offset: 37))
    model.recordScrollOffset(447, renderingID: model.renderingID, normalizedOffset: 447)
    #expect(model.currentViewport == ViewportAnchor(entryID: "fy-entry-8", offset: 47))
    model.recordContentPosition(model.rows[9].id, y: 500, renderingID: model.renderingID)
    model.visibleEntries([model.rows[9].id], renderingID: model.renderingID)
    #expect(model.currentViewport == ViewportAnchor(entryID: "fy-entry-9", offset: -53))
    model.visibleEntries([fyTarget, model.rows[9].id], renderingID: model.renderingID)
    model.recordScrollOffset(437, renderingID: model.renderingID, normalizedOffset: 437)
    #expect(model.currentViewport == ViewportAnchor(entryID: "fy-entry-8", offset: 37))

    // Immediate bounce to Following and back to For You without awaiting stop().
    model.start(query: followingQuery, account: account, reader: reader, refresh: false)
    try await waitFor(model) { model.rows.first?.id.entryID == "fl-entry-0" }
    #expect(model.state?.viewport == ViewportAnchor(entryID: "fl-entry-5", offset: 21))
    #expect(model.rows[5..<8].map(\.id.entryID) == ["fl-entry-5", "fl-entry-6", "fl-entry-7"])
    model.setPendingViewportCorrection(
      ViewportAnchor(entryID: "fl-entry-5", offset: 21), renderingID: model.renderingID)
    model.start(query: forYouQuery, account: account, reader: reader, refresh: false)
    try await waitFor(model) { model.rows.first?.id.entryID == "fy-entry-0" }
    #expect(model.state?.viewport == ViewportAnchor(entryID: "fy-entry-8", offset: 37))
    #expect(model.rows[8..<11].map(\.id.entryID) == ["fy-entry-8", "fy-entry-9", "fy-entry-10"])
    await model.stop()?.value

    // Simulate terminate & relaunch: brand new TimelineStore + TimelineReader against same disk cache.
    let restartedReader = TimelineReader(
      store: TimelineStore(), cache: cache, source: UnconfiguredTimelineDataSource())
    let restarted = TimelinePageModel()
    restarted.start(query: forYouQuery, account: account, reader: restartedReader, refresh: false)
    try await waitFor(restarted) { restarted.rows.count == 20 }
    #expect(restarted.state?.viewport == ViewportAnchor(entryID: "fy-entry-8", offset: 37))
    #expect(
      restarted.rows[8..<11].map(\.id.entryID) == ["fy-entry-8", "fy-entry-9", "fy-entry-10"])
    await restarted.stop()?.value
  }

  @MainActor private func waitFor(
    _ model: TimelinePageModel, condition: @escaping @MainActor () -> Bool
  ) async throws {
    for _ in 0..<200 {
      if condition() { return }
      try await Task.sleep(for: .milliseconds(10))
    }
    Issue.record("Timed out waiting for timeline page condition")
  }
}
