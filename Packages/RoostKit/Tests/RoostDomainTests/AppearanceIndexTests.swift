import RoostIdentity
import RoostProtocol
import Testing

@testable import RoostDomain

struct AppearanceIndexTests {
  @Test func entryAndChildIDsRemainIndependentOfPostAndSortIdentities() {
    let query = QueryIdentity(account: AccountID(userID: "SYNTHETIC-viewer"), timeline: .home)
    let post = PostIdentity(postID: "SYNTHETIC-post")
    let entry = EntryIdentity(query: query, entryID: "SYNTHETIC-entry")
    let child = TimelineModuleItem(
      id: "SYNTHETIC-child", content: .post(.present(post), repost: nil))
    let index = TimelineAppearanceIndex(entries: [
      TimelineEntry(id: entry, sortIndex: "1", content: .module([child, child])),
      TimelineEntry(id: entry, sortIndex: "2", content: .item(.label("wrong duplicate"))),
    ])
    #expect(
      index.item(at: OccurrenceIdentity(entry: entry, post: post, sortIndex: "changed")) == nil)
    #expect(
      index.item(
        at: OccurrenceIdentity(
          entry: entry, post: post, sortIndex: "changed", childID: child.id)) == child.content)
    #expect(
      index.item(
        at: OccurrenceIdentity(
          entry: entry, post: post, sortIndex: "1", childID: "missing")) == nil)
    let other = EntryIdentity(
      query: QueryIdentity(account: query.account, timeline: .search), entryID: entry.entryID)
    #expect(
      index.item(
        at: OccurrenceIdentity(
          entry: other, post: post, sortIndex: "1", childID: child.id)) == nil)
  }
}
