import Foundation
import RoostDomain
import RoostIdentity
import RoostTestSupport
import Testing

@testable import RoostUI

struct UserRelationshipProjectionTests {
  @Test(arguments: [TimelineKind.home, .search, .user], [RelationshipField.muted, .blocked])
  func confirmedRelationshipsHideHomeAndKeepExplicitProfilesReachable(
    _ timeline: TimelineKind, _ field: RelationshipField
  ) async throws {
    let owner = AccountRef(id: AccountID(userID: "synthetic-owner"), sessionGeneration: 1)
    let user = UserIdentity(userID: "fixture-user")
    let store = TimelineStore()
    let query = QueryIdentity(account: owner.id, timeline: timeline, owner: user.userID)
    let binding = try await store.bind(slotID: UUID(), query: query, account: owner)
    let ticket = try await store.begin(.refresh, binding: binding)
    let page = delivery(ticket, text: "A synthetic post")
    try await store.commit(page.batch, ticket: ticket, lease: page.lease, now: page.receivedAt)
    let projector = TimelineProjector()
    #expect(try await projector.project(store.snapshot(binding)).count == 1)
    try await commitRelationships(
      [
        RelationshipPatch(
          account: owner.id, user: user,
          fetchedAt: Date(), fields: [field: .value(true)])
      ], store: store, account: owner)
    let rows = try await projector.project(store.snapshot(binding))
    #expect(rows.count == (timeline == .home ? 0 : 1))
    if case .post(let post) = rows.first?.children.first?.content {
      #expect((field == .muted ? post.author?.muted : post.author?.blocked) == true)
    }
    try await commitRelationships(
      [
        RelationshipPatch(
          account: owner.id, user: user,
          fetchedAt: Date(), fields: [field: .value(false)])
      ], store: store, account: owner)
    #expect(try await projector.project(store.snapshot(binding)).count == 1)
  }
}
