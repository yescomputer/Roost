import Foundation
import RoostComposition
import RoostDomain
import RoostIdentity
import RoostLive
import RoostProtocol
import RoostUI
import Testing

@testable import RoostSynthetic

@MainActor @Suite(.serialized) struct SyntheticProfileScenesTests {
  @Test(arguments: ["900001", "900002"])
  func knownFollowerSceneNeverReturnsTheProfileAsItsOwnFollower(_ id: String) async throws {
    let s = try await UnsentTestSystem.make()
    defer { s.close() }
    let config = try DevelopmentReadingConfiguration.synthetic(
      service: s.accounts, root: s.root, profileMode: "followed")
    let backend = try #require(config.backend as? SyntheticServiceBackend)
    let target = UserIdentity(userID: id)
    let source = backend.profile
    let context = try await source.followingContext(target, cursor: nil, owner: s.owner)
    #expect(!context.users.isEmpty)
    #expect(context.users.allSatisfy { $0.id != target && $0.id.userID != s.owner.id.userID })
    #expect(FollowingContextSummary(page: context, owner: s.owner, target: target).visible)
  }

  @Test func scrollingSceneContainsEnoughPostsOnTheAuthorsProfile() async throws {
    let s = try await UnsentTestSystem.make()
    defer { s.close() }
    let config = try DevelopmentReadingConfiguration.synthetic(
      service: s.accounts, root: s.root, extraPosts: 100)
    let backend = try #require(config.backend as? SyntheticServiceBackend)
    let source = backend.makeTimelineSource(challenges: ChallengeCoordinator())
    let store = TimelineStore()
    let binding = try await store.bind(
      slotID: UUID(), query: .init(account: s.owner.id, timeline: .user, owner: "900001"),
      account: s.owner)
    let ticket = try await store.begin(.refresh, binding: binding)
    let delivery = try await source.fetch(ticket)
    try await store.commit(delivery.batch, ticket: ticket, lease: delivery.lease)
    await source.release(delivery.lease)
    let snapshot = try await store.snapshot(binding)
    let generated = snapshot.posts.values.filter { $0.post.id.postID.hasPrefix("810") }
    #expect(generated.count == 50)
    #expect(generated.allSatisfy { $0.post.author == UserIdentity(userID: "900001") })
  }

  @Test(arguments: [
    "success", "followed", "off", "unknown", "refusal", "not-followed", "missing", "empty", "error",
  ])
  func actualConfigurationProvidesProfileServicesAndEveryScene(_ mode: String) async throws {
    let s = try await UnsentTestSystem.make()
    defer { s.close() }
    let config = try DevelopmentReadingConfiguration.synthetic(
      service: s.accounts, root: s.root, profileMode: mode)
    let backend = try #require(config.backend as? SyntheticServiceBackend)
    let source = backend.profile
    let details = backend.profile
    let target = UserIdentity(userID: "900002")
    if mode == "error" {
      await #expect(throws: (any Error).self) {
        try await source.relationship(target, owner: s.owner, fresh: true)
      }
      await #expect(throws: (any Error).self) {
        try await details.about(target, username: "roost_reader", owner: s.owner)
      }
      return
    }
    let value = try await source.relationship(target, owner: s.owner, fresh: true)
    #expect(value.value.wantRetweets == (mode == "missing" ? nil : mode != "off"))
    #expect(
      value.value.following
        == (mode == "missing" ? nil : ["followed", "off", "unknown", "refusal"].contains(mode)))
    let about = try await details.about(target, username: "roost_reader", owner: s.owner)
    #expect(about.basedIn == (["missing", "empty"].contains(mode) ? nil : "Synthetic region"))
    #expect(about.usernameChanges == (["missing", "empty"].contains(mode) ? nil : 0))
    let context = try await details.followingContext(target, cursor: nil, owner: s.owner)
    #expect(context.users.count == (mode == "empty" ? 0 : 1))
    #expect(context.totalCount == (mode == "missing" ? nil : mode == "empty" ? 0 : 7))
    let outcome = await source.changeReposts(false, target: target, owner: s.owner)
    if mode == "unknown" {
      #expect(outcome.outcome == .unknown && outcome.dispatched)
    } else if mode == "refusal" {
      #expect(outcome.outcome == .refused([186]))
    } else if ["followed", "off"].contains(mode) {
      #expect(outcome.outcome == .confirmed(.readBack))
    } else {
      #expect(!outcome.dispatched)
    }
    #expect(await s.transport.counts().writes == 0)
  }
  @Test func ordinarySyntheticFollowAndBlockAreReadBackByTheSameProfileSource() async throws {
    let s = try await UnsentTestSystem.make()
    defer { s.close() }
    let config = try DevelopmentReadingConfiguration.synthetic(service: s.accounts, root: s.root)
    let backend = try #require(config.backend as? SyntheticServiceBackend)
    let source = backend.profile
    let follow = backend.makeFollowing()
    let target = UserIdentity(userID: "900001")
    #expect(
      try await source.relationship(target, owner: s.owner, fresh: true).value.following == false)
    _ = try await follow.setFollowing(true, user: target, owner: s.owner)
    #expect(
      try await source.relationship(target, owner: s.owner, fresh: true).value.following == true)
    #expect(
      await source.changeReposts(false, target: target, owner: s.owner).outcome
        == .confirmed(.readBack))
    _ = try await follow.setFollowing(false, user: target, owner: s.owner)
    #expect(
      try await source.relationship(target, owner: s.owner, fresh: true).value.following == false)
    #expect(await source.changeReposts(true, target: target, owner: s.owner).dispatched == false)
  }
  @Test(arguments: ["success", "empty", "error"], ["reposts", "verified", "known"])
  func actualSyntheticPageConfigurationSupportsNonemptyEmptyAndFailedNewSections(
    _ mode: String, _ section: String
  ) async throws {
    let s = try await UnsentTestSystem.make()
    defer { s.close() }
    let config = try DevelopmentReadingConfiguration.synthetic(
      service: s.accounts, root: s.root, profileMode: mode)
    let backend = try #require(config.backend as? SyntheticServiceBackend)
    let source = backend.makeTimelineSource(challenges: ChallengeCoordinator())
    let store = TimelineStore()
    let query = QueryIdentity(
      account: s.owner.id, timeline: section == "reposts" ? .user : .userDirectory, owner: "900002",
      child: section)
    let binding = try await store.bind(slotID: UUID(), query: query, account: s.owner)
    let ticket = try await store.begin(.refresh, binding: binding)
    if mode == "error" {
      await #expect(throws: (any Error).self) { try await source.fetch(ticket) }
      return
    }
    let delivery = try await source.fetch(ticket)
    try await source.validate(delivery.lease)
    try await store.commit(delivery.batch, ticket: ticket, lease: delivery.lease)
    await source.release(delivery.lease)
    let rows = try await TimelineProjector().project(store.snapshot(binding)).filter { !$0.pinned }
    #expect(rows.isEmpty == (mode == "empty"))
    if section == "reposts", mode == "success" {
      let post = try #require(
        rows.flatMap(\.children).compactMap {
          if case .post(let row) = $0.content { row } else { nil }
        }.first)
      #expect(post.isRepost && post.repostedByUser == UserIdentity(userID: "900002"))
      #expect(post.repostedBy == "@roost_reader")
      #expect(post.id != nil && post.author?.id != post.repostedByUser)
    }
  }
}
