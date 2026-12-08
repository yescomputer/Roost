import Foundation
import RoostComposition
import RoostDomain
import RoostIdentity
import RoostLive
import RoostProtocol
import Testing

@testable import RoostSynthetic
@testable import RoostUI

@MainActor @Suite(.serialized) struct SyntheticPostActionScenesTests {
  @Test func discoveryDirectoryTargetSurvivesNormalizationStoreAndPresentation() async throws {
    let s = try await UnsentTestSystem.make()
    defer { s.close() }
    let configuration = try DevelopmentReadingConfiguration.synthetic(
      service: s.accounts, root: s.root)
    let backend = try #require(configuration.backend as? SyntheticServiceBackend)
    let source = backend.makeTimelineSource(challenges: ChallengeCoordinator())
    let store = TimelineStore()
    for kind in [TimelineKind.explore, .exploreSegment, .connectPeople] {
      let query = QueryIdentity(account: s.owner.id, timeline: kind)
      let binding = try await store.bind(slotID: UUID(), query: query, account: s.owner)
      let ticket = try await store.begin(.refresh, binding: binding)
      let delivery = try await source.fetch(ticket)
      try await store.commit(delivery.batch, ticket: ticket, lease: delivery.lease)
      await source.release(delivery.lease)
      let snapshot = try await store.snapshot(binding)
      let raw = try await TimelineProjector().project(snapshot)
      let presentation = try await TimelinePresentation.prepare(
        .init(
          snapshot: snapshot, rawRows: raw, previousRows: [], previousLocalRows: [],
          previousState: nil, newPostEntries: [], noticeDismissed: false, options: .init(),
          searchText: ""))
      let module = try #require(presentation.rows.first { $0.connectsPeople == true })
      #expect(module.moduleTitle == "Who to follow" && module.preservesContext)
      #expect(module.children.contains { if case .user = $0.content { true } else { false } })
    }
  }

  @Test func syntheticReplyCursorReadsTheNextVisibleChild() async throws {
    let s = try await UnsentTestSystem.make()
    defer { s.close() }
    let configuration = try DevelopmentReadingConfiguration.synthetic(
      service: s.accounts, root: s.root)
    let backend = try #require(configuration.backend as? SyntheticServiceBackend)
    let source = backend.makeTimelineSource(challenges: ChallengeCoordinator())
    let store = TimelineStore()
    let binding = try await store.bind(
      slotID: UUID(), query: QueryIdentity(account: s.owner.id, timeline: .post, owner: "800072"),
      account: s.owner)
    for direction in [LoadDirection.refresh, .append] {
      let ticket = try await store.begin(direction, binding: binding)
      let delivery = try await source.fetch(ticket)
      #expect(delivery.batch.issues.isEmpty)
      try await store.commit(delivery.batch, ticket: ticket, lease: delivery.lease)
      await source.release(delivery.lease)
      let snapshot = try await store.snapshot(binding)
      if direction == .refresh {
        #expect(snapshot.state.cursors[.bottom]?.token == "SYNTHETIC-replies-next")
      } else {
        #expect(
          snapshot.posts[PostIdentity(postID: "800073")]?.post.content != nil)
        #expect(
          snapshot.state.entries.flatMap(\.occurrences).contains { $0.post.postID == "800073" })
      }
    }
  }

  @Test func syntheticAnalyticsAndVideoPositive() async throws {
    let s = try await UnsentTestSystem.make()
    defer { s.close() }
    let configuration = try DevelopmentReadingConfiguration.synthetic(
      service: s.accounts, root: s.root)
    let backend = try #require(configuration.backend as? SyntheticServiceBackend)
    let model = PostAnalyticsModel()
    await model.load(
      .init(postID: "SYNTHETIC-owned"), owner: s.owner,
      source: backend.postActions)
    #expect(!model.failed)
    let analytics = try #require(model.value)
    #expect(analytics.metrics.count == 6)
    #expect(analytics.metrics.first { $0.name == "Follows" }?.value == nil)
    #expect(analytics.metrics.first { $0.name == "Follows" }?.display == "—")
    let source = backend.makeTimelineSource(challenges: ChallengeCoordinator())
    for id in ["800004", "800041"] {
      let store = TimelineStore()
      let binding = try await store.bind(
        slotID: UUID(),
        query: QueryIdentity(account: s.owner.id, timeline: .post, owner: id), account: s.owner)
      let ticket = try await store.begin(.refresh, binding: binding)
      let delivery = try await source.fetch(ticket)
      try await store.commit(delivery.batch, ticket: ticket, lease: delivery.lease)
      await source.release(delivery.lease)
      let snapshot = try await store.snapshot(binding)
      let videos = snapshot.posts.values.flatMap { $0.post.media ?? [] }.filter {
        $0.kind == .video
      }
      #expect(!videos.isEmpty)
      #expect(videos.contains { MediaAccess(warning: nil, isRevealed: false).canDownload($0) })
    }
  }
  @Test(arguments: ["settings-unknown", "settings-error", "settings-ineligible"])
  func syntheticSettingsExceptionalScenes(_ mode: String) async throws {
    let s = try await UnsentTestSystem.make()
    defer { s.close() }
    let configuration = try DevelopmentReadingConfiguration.synthetic(
      service: s.accounts,
      root: s.root, postActionsMode: mode)
    let backend = try #require(configuration.backend as? SyntheticServiceBackend)
    let model = SensitiveMediaSettingsModel(source: backend.postActions, owner: s.owner)
    await model.load()
    #expect(!model.writable)
    #expect(model.failed == (mode == "settings-error"))
    if mode == "settings-ineligible" { #expect(model.value?.canAllow == false) }
    if mode == "settings-unknown" { #expect(model.value?.displaySensitiveMedia == nil) }
    await model.change(true)
    #expect(model.result == nil)
  }
}
