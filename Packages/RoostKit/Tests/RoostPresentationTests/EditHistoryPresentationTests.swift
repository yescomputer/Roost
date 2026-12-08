import Foundation
import RoostIdentity
import RoostProtocol
import RoostText
import Testing

@testable import RoostDomain
@testable import RoostUI

struct EditHistoryPresentationTests {
  @Test func oldVersionsAreReadableOnlyInTheirHistoryAndEveryVersionIsReadOnlyThere() async throws {
    let account = AccountID(userID: "viewer")
    let owner = AccountRef(id: account, sessionGeneration: 1)
    let old = PostIdentity(postID: "old")
    let latest = PostIdentity(postID: "latest")
    for timeline in [TimelineKind.home, .editHistory] {
      let query = QueryIdentity(account: account, timeline: timeline, owner: latest.postID)
      let binding = TimelineBinding(slotID: UUID(), identity: UUID(), query: query, account: owner)
      var state = TimelineState(query: query)
      var posts: [PostIdentity: PostProjection] = [:]
      for (index, id) in [old, latest].enumerated() {
        state.entries.append(
          TimelineEntry(
            id: EntryIdentity(query: query, entryID: id.postID), sortIndex: String(index),
            content: .item(.post(.present(id), repost: nil))))
        var record = PostRecord(id: id)
        record.content = .plain(
          TextDocument(rawText: id.postID, textRevision: "fixture", indexUnit: .unicodeScalar))
        record.editHistory = PostEditHistory(versions: [old, latest], containing: id)
        var viewer = ViewerState(account: account)
        viewer.visibility = id == old ? .historicalVersion : .visible
        posts[id] = PostProjection(post: record, viewer: viewer)
      }
      let snapshot = TimelineSnapshot(binding: binding, state: state, posts: posts, users: [:])
      let rows = try await TimelineProjector().project(snapshot)
      let projected = rows.flatMap(\.children).compactMap { child -> PostRowModel? in
        if case .post(let post) = child.content { return post }
        return nil
      }
      #expect(projected.filter(\.available).count == (timeline == .home ? 1 : 2))
      #expect(
        projected.filter(\.available).allSatisfy {
          $0.readOnlyHistory == (timeline == .editHistory)
        })
    }
  }
}
