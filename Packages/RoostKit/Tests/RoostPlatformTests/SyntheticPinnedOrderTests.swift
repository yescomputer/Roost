import Foundation
import RoostDomain
import RoostIdentity
import RoostLive
import RoostProtocol
import Testing

@testable import RoostPlatform
@testable import RoostSynthetic

struct SyntheticPinnedOrderTests {
  @Test func sparseDirectoryCandidatesCanBePinnedReadBackAndRemovedWithoutChangingTheDirectory()
    async throws
  {
    let account = AccountID(userID: "synthetic-a")
    let query = QueryIdentity(account: account, timeline: .pinnable)
    let page = try #require(SyntheticTimelines.page(for: query, direction: .refresh))
    #expect(page.shape == .pinnableTimelines)
    let batch = try await page.shape.normalize(
      page.payload, profile: SyntheticTimelines.profile,
      context: NormalizationContext(query: query, direction: .refresh, responseRevision: "test"))
    #expect(batch.issues.isEmpty)
    guard case .add(let entries) = batch.patch.instructions.last else {
      Issue.record("Missing directory")
      return
    }
    #expect(
      entries.map(\.id.entryID) == [
        "list-700002", "community-600002", "topic-synthetic-ai", "topic-synthetic-software",
      ])
    guard case .item(.list(let list)) = entries[0].content,
      case .item(.community(let community)) = entries[1].content
    else {
      Issue.record("Missing sparse list or community")
      return
    }
    #expect(list.ownerID == nil && list.following == nil)
    #expect(community.role == nil && community.memberCount == nil)
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let writes = SyntheticWrites(directory: root)
    writes.pin(.list(list.id), account: account)
    writes.pin(.community(community.id), account: account)
    let pinned: JSONValue = .object(["pinned_timelines": .array([])])
    let restored = SyntheticWrites(directory: root)
    let read = try #require(
      restored.apply(to: pinned, account: account).at(["pinned_timelines"])?.arrayValue)
    try #require(read.count == 4)
    #expect(read[2].at(["list", "id_str"]) == .string(list.id))
    #expect(read[3].at(["community_results", "result", "rest_id"]) == .string(community.id))
    #expect(restored.apply(to: page.payload, account: account) == page.payload)
    restored.setPinned([.list("700001"), .community("600001")], account: account)
    let remaining = try #require(
      restored.apply(to: pinned, account: account).at(["pinned_timelines"])?.arrayValue)
    #expect(remaining.count == 2)
    #expect(restored.apply(to: page.payload, account: account) == page.payload)
  }

  @Test func syntheticServerRestoresTagsAcrossRelaunchWithoutMixingAccounts() {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let a = AccountID(userID: "synthetic-a")
    let b = AccountID(userID: "synthetic-b")
    let payload: JSONValue = .object(["pinned_timelines": .array([])])
    let writes = SyntheticWrites(directory: root)
    writes.setPinned([.tag("synthetic-ai"), .list("700001")], account: a)
    let expected = writes.apply(to: payload, account: a)
    let restored = SyntheticWrites(directory: root)
    #expect(restored.apply(to: payload, account: a) == expected)
    #expect(restored.apply(to: payload, account: b) == payload)
    restored.setPinned([], account: a)
    #expect(SyntheticWrites(directory: root).apply(to: payload, account: a) == payload)
  }
  @Test func accountsKeepIndependentPinnedOrdersAndUnfollowingRemovesOnlyItsOwnPin() {
    let writes = SyntheticWrites()
    let a = AccountID(userID: "synthetic-a")
    let b = AccountID(userID: "synthetic-b")
    let payload: JSONValue = .object(["pinned_timelines": .array([])])
    writes.setPinned([.community("600001"), .list("700001")], account: a)
    writes.setPinned([.list("700001"), .community("600001")], account: b)
    let aRead = writes.apply(to: payload, account: a)
    let bRead = writes.apply(to: payload, account: b)
    #expect(aRead != bRead)
    writes.followList(false, list: "700001", account: a)
    #expect(writes.apply(to: payload, account: b) == bRead)
    #expect(writes.apply(to: payload, account: a).at(["pinned_timelines"])?.arrayValue?.count == 1)
    writes.followList(true, list: "700001", account: a)
    writes.pin(.list("700001"), account: a)
    #expect(writes.apply(to: payload, account: a) == aRead)
  }
}
