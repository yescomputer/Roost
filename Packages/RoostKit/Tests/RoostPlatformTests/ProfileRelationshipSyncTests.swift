import Foundation
import RoostDomain
import RoostIdentity
import RoostLive
import RoostProtocol
import RoostUI
import Testing

@MainActor @Suite(.serialized) struct ProfileRelationshipSyncTests {
  @Test(arguments: [false, true])
  func confirmedRepostPreferenceReachesAllAccountSurfacesAndLeavesAnotherAccountUntouched(
    _ desired: Bool
  ) async throws {
    let s = try await ProfileServiceTestSystem.make()
    defer { s.base.close() }
    let surfaces = ["profile", "followers", "following", "verified", "known", "context"]
    var bindings: [TimelineBinding] = []
    for surface in surfaces {
      bindings.append(
        try await s.bind(surface == "profile" ? .user : .userDirectory, child: surface))
    }
    let other = AccountRef(id: AccountID(userID: "SYNTHETIC-other"), sessionGeneration: 1)
    let foreign = try await s.bind(.user, account: other)
    let foreignValue = ProfileRelationship(
      source: UserIdentity(userID: other.id.userID), target: s.target, following: false,
      wantRetweets: !desired)
    try await s.store.applyProfileRelationship(
      foreignValue, observation: s.context.observations.begin(other), account: other)
    let model = ProfileRelationsModel(source: s.source, store: s.store, owner: s.owner)
    let target = FollowTarget(owner: s.owner, user: s.target)
    await s.transport.configure(retweets: !desired)
    await model.refresh(target)
    await model.change(desired, target: target, followed: true)
    #expect(model.results[target]?.outcome == .confirmed(.ack))
    for binding in bindings {
      let snapshot = try await s.store.snapshot(binding)
      #expect(snapshot.relationships[s.target]?.fields[.wantsReposts] == desired)
      let row = try #require(
        try await TimelineProjector().project(snapshot).flatMap(\.children).compactMap {
          if case .user(let user) = $0.content { user } else { nil }
        }.first)
      #expect(row.followed == true && row.wantsReposts == desired)
    }
    #expect(
      try await s.store.snapshot(foreign).relationships[s.target]?.fields[.wantsReposts] == !desired
    )
    #expect(
      try await s.store.snapshot(foreign).relationships[s.target]?.fields[.following] == false)
  }
  @Test(arguments: [JSONValue.null, .string("SYNTHETIC-wrong-type")])
  func partialRelationshipRetainsKnownValuesButCannotAuthorizeAnotherWrite(_ absent: JSONValue)
    async throws
  {
    let s = try await ProfileServiceTestSystem.make()
    defer { s.base.close() }
    let binding = try await s.bind()
    let model = ProfileRelationsModel(source: s.source, store: s.store, owner: s.owner)
    let target = FollowTarget(owner: s.owner, user: s.target)
    await model.refresh(target)
    var row = try #require(await s.transport.relationship(true).objectValue)
    var relationship = try #require(row["relationship"]?.objectValue)
    relationship["source"] = .object([
      "id_str": .string(s.owner.id.userID), "following": absent, "want_retweets": absent,
    ])
    row["relationship"] = .object(relationship)
    await s.transport.overrides(relationship: .array([.object(row)]))
    await model.refresh(target)
    #expect(
      model.values[target]?.value.following == true
        && model.values[target]?.value.wantRetweets == true)
    #expect(!model.canChange(target, followed: true))
    await model.change(false, target: target, followed: true)
    #expect(await s.transport.writes == 0)
    #expect(
      try await s.store.snapshot(binding).relationships[s.target]?.fields[.wantsReposts] == true)
  }
  @Test func confirmedUnfollowInvalidatesMenuImmediatelyAndTheModelSendsNoPOST()
    async throws
  {
    let s = try await ProfileServiceTestSystem.make()
    defer { s.base.close() }
    let binding = try await s.bind()
    let model = ProfileRelationsModel(source: s.source, store: s.store, owner: s.owner)
    let target = FollowTarget(owner: s.owner, user: s.target)
    await model.refresh(target)
    #expect(model.canChange(target, followed: true))
    try await s.store.applyFollow(false, user: s.target, followerChange: -1, account: s.owner)
    model.relationshipChanged(target)
    #expect(!model.canChange(target, followed: false))
    await s.transport.configureFollowing(false)
    await model.refresh(target)
    await model.change(false, target: target, followed: false)
    #expect(await s.transport.writes == 0)
    #expect(
      try await s.store.snapshot(binding).relationships[s.target]?.fields[.following] == false)
  }
}
