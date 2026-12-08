import Foundation
import RoostApplication
import RoostComposition
import RoostDomain
import RoostIdentity
import RoostLive
import RoostNetworking
import RoostPersistence
import RoostProtocol
import Testing

@testable import RoostSynthetic
@testable import RoostUI

@MainActor @Suite(.serialized) struct SyntheticSearchListSceneTests {
  @Test func emptyBookmarkPageCarriesARealContinuationAndEndsAfterItsNextRead() async throws {
    let s = try await UnsentTestSystem.make()
    defer { s.close() }
    let config = try DevelopmentReadingConfiguration.synthetic(
      service: s.accounts, root: s.root,
      searchListsMode: "bookmark-empty-page")
    let backend = try #require(config.backend as? SyntheticServiceBackend)
    let source = backend.makeTimelineSource(challenges: ChallengeCoordinator())
    let store = TimelineStore()
    let binding = try await store.bind(
      slotID: UUID(), query: .init(account: s.owner.id, timeline: .bookmarks), account: s.owner)
    for direction in [LoadDirection.refresh, .append] {
      let ticket = try await store.begin(direction, binding: binding)
      let delivery = try await source.fetch(ticket)
      try await store.commit(delivery.batch, ticket: ticket, lease: delivery.lease)
      await source.release(delivery.lease)
      let snapshot = try await store.snapshot(binding)
      if direction == .refresh {
        #expect(snapshot.posts.isEmpty)
        #expect(snapshot.state.cursors[.bottom]?.token == "SYNTHETIC-bookmarks-next")
      } else {
        #expect(snapshot.posts[PostIdentity(postID: "800001")] != nil)
        #expect(snapshot.state.loads[.append] == .exhausted)
      }
    }
  }

  @Test(arguments: ["success", "mute-on", "mute-unknown", "mute-write-unknown"])
  func theCompiledMutingScenesReachTheirActualModelStates(_ mode: String) async throws {
    let s = try await SearchListMutationSystem.make()
    defer { s.base.close() }
    let config = try DevelopmentReadingConfiguration.synthetic(
      service: s.base.accounts, root: s.base.root, searchListsMode: mode)
    let backend = try #require(config.backend as? SyntheticServiceBackend)
    let model = ListAppearanceModel(
      muting: backend.searchLists, banners: backend.searchLists, owner: s.base.owner)
    await model.load("700002", owner: s.base.owner)
    #expect(
      model.states["700002"]?.value?.muting == (mode == "mute-unknown" ? nil : mode == "mute-on"))
    #expect(model.canMute("700002") == (mode != "mute-unknown"))
    if mode == "mute-write-unknown" {
      await model.changeMuting(true, id: "700002")
      #expect(model.states["700002"]?.muteResult?.outcome == .unknown)
      #expect(!model.canMute("700002"))
      await model.load("700002", owner: s.base.owner)
      #expect(model.canMute("700002"))
    }
  }
  @Test func theCompiledBookmarkFallbackSceneFailsOnceThenUsesTheServerOnExplicitRetry()
    async throws
  {
    let s = try await SearchListMutationSystem.make()
    defer { s.base.close() }
    let config = try DevelopmentReadingConfiguration.synthetic(
      service: s.base.accounts, root: s.base.root, extraPosts: 60, searchListsMode: "bookmark-error"
    )
    let backend = try #require(config.backend as? SyntheticServiceBackend)
    let source = backend.makeTimelineSource(challenges: ChallengeCoordinator())
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: s.base.root), source: source)
    let model = BookmarkSearchModel(owner: s.base.owner)
    model.submit("Roost", owner: s.base.owner)
    let old = model.generation
    model.server.start(
      query: try #require(model.serverQuery), account: s.base.owner, reader: reader,
      exposureActive: false)
    model.server.reload()
    do {
      try await BookmarkSearchChainTests().wait {
        guard let load = model.server.state?.loads[.refresh] else { return false }
        if case .failed = load { return true }
        return false
      }
    } catch {
      Issue.record(
        "Initial synthetic search: phase=\(model.server.phase), loads=\(String(describing: model.server.state?.loads))"
      )
      model.stop()
      return
    }
    model.serverChanged(generation: old, owner: s.base.owner)
    #expect(model.source == .localFallback)
    model.submit("Roost", owner: s.base.owner)
    model.server.start(
      query: try #require(model.serverQuery), account: s.base.owner, reader: reader,
      exposureActive: false)
    model.server.reload()
    do { try await BookmarkSearchChainTests().wait { !model.server.rows.isEmpty } } catch {
      Issue.record(
        "Retried synthetic search: phase=\(model.server.phase), loads=\(String(describing: model.server.state?.loads))"
      )
      model.stop()
      return
    }
    model.serverChanged(generation: model.generation, owner: s.base.owner)
    #expect(model.source == .server)
    model.stop()
  }
  @Test func notificationBadgeSceneHasUnreadRowsOutsideTheInitialViewportInBothQueries()
    async throws
  {
    let s = try await SearchListMutationSystem.make()
    defer { s.base.close() }
    let config = try DevelopmentReadingConfiguration.synthetic(
      service: s.base.accounts, root: s.base.root, searchListsMode: "notification-badges")
    let backend = try #require(config.backend as? SyntheticServiceBackend)
    let source = backend.makeTimelineSource(challenges: ChallengeCoordinator())
    let store = TimelineStore()
    for tab in [NotificationTab.all, .mentions] {
      let binding = try await store.bind(
        slotID: UUID(),
        query: QueryIdentity(
          account: s.base.owner.id, timeline: .notifications, child: tab.queryChild),
        account: s.base.owner)
      let ticket = try await store.begin(.refresh, binding: binding)
      let delivery = try await source.fetch(ticket)
      try await source.validate(delivery.lease)
      try await store.commit(delivery.batch, ticket: ticket, lease: delivery.lease)
      await source.release(delivery.lease)
      let snapshot = try await store.snapshot(binding)
      #expect(snapshot.state.unreadEntries.filter(\.value).count == 16)
      let rows = try await TimelineProjector().project(snapshot)
      #expect(NotificationGrouping(rows).rows.count == 16)
    }
  }
}
