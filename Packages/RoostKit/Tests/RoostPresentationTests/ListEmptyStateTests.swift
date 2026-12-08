import Foundation
import RoostIdentity
import RoostProtocol
import Testing

@testable import RoostDomain
@testable import RoostUI

struct ListEmptyStateTests {
  @Test(arguments: [TimelineKind.lists, .list, .communitiesExplore])
  func boundaryCursorsDoNotSuppressTheEmptyState(kind: TimelineKind) async throws {
    let store = TimelineStore()
    let query = QueryIdentity(account: owner.id, timeline: kind)
    let binding = try await store.bind(slotID: UUID(), query: query, account: owner)
    let ticket = try await store.begin(.refresh, binding: binding)
    let cursor = TimelineCursor(token: "SYNTHETIC-terminal")
    let entries = [CursorPosition.top, .bottom].map { position in
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "SYNTHETIC-\(position)"),
        sortIndex: "0", content: .item(.cursor(position, cursor)))
    }
    try await store.commit(
      NormalizedBatch(
        entities: EntityDelta(),
        patch: TimelinePatch(
          query: query, direction: .refresh,
          instructions: [.clear, .add(entries), .terminate(.append)]), issues: []),
      ticket: ticket,
      lease: RequestLease(
        credential: CredentialRef(
          account: owner,
          audience: .xWeb, mode: .cookie, revision: 1), queryGeneration: ticket.generation))
    let snapshot = try await store.snapshot(binding)
    let projected = try await TimelineProjector().project(snapshot)
    #expect(projected.isEmpty)
    #expect(!TimelineContinuation.hasMore(in: snapshot.state))
    #expect(snapshot.state.loads[.append] == .exhausted)
    var rawState = snapshot.state
    rawState.entries = entries
    let retained = TimelineSnapshot(binding: binding, state: rawState, posts: [:], users: [:])
    let retainedRows = try await TimelineProjector().project(retained)
    #expect(retainedRows.isEmpty)
  }
  @Test func terminalCursorAllowsEmptyStateAndNeverOffersAnotherPage() {
    var page = TimelineState(
      query: QueryIdentity(account: owner.id, timeline: .list, owner: "list"))
    #expect(!TimelineContinuation.hasMore(in: nil))
    #expect(!TimelineContinuation.hasMore(in: page))
    page.cursors[.bottom] = TimelineCursor(token: "SYNTHETIC-next")
    #expect(!TimelineContinuation.hasMore(in: page))
    #expect(state(incomplete: TimelineContinuation.hasMore(in: page)) == .addMembers)
    page.entries = [
      TimelineEntry(
        id: EntryIdentity(query: page.query, entryID: "post"),
        sortIndex: "1", content: .item(.post(.present(PostIdentity(postID: "post")), repost: nil)))
    ]
    #expect(TimelineContinuation.hasMore(in: page))
    #expect(state(incomplete: TimelineContinuation.hasMore(in: page)) == nil)
    page.loads[.append] = .exhausted
    #expect(!TimelineContinuation.hasMore(in: page))
    #expect(state(incomplete: TimelineContinuation.hasMore(in: page)) == .addMembers)
  }
  @Test(arguments: [TimelineKind.search, .list])
  func emptyResponsesWithBottomTokensNeverOfferPaging(_ kind: TimelineKind) {
    let query = QueryIdentity(account: owner.id, timeline: kind, owner: "empty-list", child: "user")
    var page = TimelineState(query: query)
    let cursor = TimelineCursor(token: "SYNTHETIC-bottom")
    page.cursors[.bottom] = cursor
    page.entries = [
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "bottom"),
        sortIndex: "0", content: .item(.cursor(.bottom, cursor)))
    ]
    if kind == .list {
      page.entries.insert(
        TimelineEntry(
          id: EntryIdentity(query: query, entryID: "header"),
          sortIndex: "1",
          content: .item(.list(ListSummary(id: "empty-list", name: "Empty", memberCount: 0)))),
        at: 0)
    }
    #expect(!TimelineContinuation.hasMore(in: page))
  }
  let owner = AccountRef(id: AccountID(userID: "local-list-owner"), sessionGeneration: 1)
  private func state(
    members: Int? = 0, own: Bool = true, fresh: Bool = true, loading: Bool = false,
    failed: Bool = false, incomplete: Bool = false, visiblePosts: Bool = false,
    responsePosts: Bool = false, otherContent: Bool = false, canManage: Bool = true
  ) -> ListTimelineEmptyState? {
    ListTimelineEmptyState.resolve(
      list: ListSummary(
        id: "local-list", name: "Reading", memberCount: members,
        ownerID: own ? owner.id.userID : "another-owner"),
      owner: owner, fresh: fresh, loading: loading, failed: failed, incomplete: incomplete,
      visiblePosts: visiblePosts, responsePosts: responsePosts, otherContent: otherContent,
      canManage: canManage)
  }
  @Test func onlyFreshCompleteOwnedZeroMemberListsOfferAddingMembers() {
    #expect(state() == .addMembers)
    #expect(state(members: nil) == .noPosts)
    #expect(state(members: 1) == .noPosts)
    #expect(state(own: false) == .noPosts)
    #expect(state(canManage: false) == .noPosts)
    #expect(state(fresh: false) == nil)
    #expect(state(loading: true) == nil)
    #expect(state(failed: true) == nil)
    #expect(state(incomplete: true) == nil)
    #expect(state(visiblePosts: true) == nil)
    #expect(state(otherContent: true) == nil)
    #expect(state(responsePosts: true) == .filtered)
  }
  @Test func memberSearchAndIncompleteOrUnavailableDirectoriesCannotClaimNoMembers() {
    func resolve(
      searched: Bool = false, fresh: Bool = true, complete: Bool = true,
      responseEmpty: Bool = true, knownEmpty: Bool = true
    ) -> ListPeopleEmptyState {
      ListPeopleEmptyState.resolve(
        memberDirectory: true, searched: searched,
        fresh: fresh, complete: complete, responseEmpty: responseEmpty,
        knownEmptyMembers: knownEmpty)
    }
    #expect(resolve() == .noMembers)
    #expect(resolve(searched: true) == .noMatchingMembers)
    #expect(resolve(fresh: false) == .notLoaded)
    #expect(resolve(complete: false) == .notLoaded)
    #expect(resolve(responseEmpty: false) == .notLoaded)
    #expect(resolve(knownEmpty: false) == .notLoaded)
    #expect(
      ListPeopleEmptyState.resolve(
        memberDirectory: false, searched: true, fresh: true,
        complete: true, responseEmpty: true, knownEmptyMembers: false) == .noPeople)
  }

  @Test func terminatedMemberDirectoryCanRetainItsTerminalCursors() {
    let query = QueryIdentity(account: owner.id, timeline: .listMembers, owner: "local-list")
    let cursor = TimelineCursor(token: "SYNTHETIC-opaque")
    var state = TimelineState(query: query)
    state.lastRefresh = TimelineReadReceipt(startedAt: .now, issues: [])
    state.cursors[.bottom] = cursor
    state.loads[.append] = .exhausted
    state.entries = [
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "SYNTHETIC-bottom"), sortIndex: "0",
        content: .item(.cursor(.bottom, cursor)))
    ]
    func resolve(_ state: TimelineState) -> ListPeopleEmptyState {
      .resolve(memberDirectory: true, searched: false, state: state, knownEmptyMembers: true)
    }
    #expect(resolve(state) == .noMembers)
    state.loads[.append] = .idle
    #expect(resolve(state) == .notLoaded)
    state.loads[.append] = .exhausted
    state.loads[.refresh] = .failed(.transport)
    #expect(resolve(state) == .notLoaded)
    state.loads[.refresh] = .idle
    state.entries.append(
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "SYNTHETIC-unknown"), sortIndex: "1",
        content: .item(.unknown(rawType: "SYNTHETIC", link: nil))))
    #expect(resolve(state) == .notLoaded)
  }
}

struct DetailRepliesEmptyStateTests {
  let owner = AccountRef(id: AccountID(userID: "detail-reader"), sessionGeneration: 1)
  @Test func terminalCursorsDoNotHideOtherAvailableReplyRanges() {
    var state = TimelineState(
      query: QueryIdentity(account: owner.id, timeline: .post, owner: "focus"))
    let cursor = TimelineCursor(token: "SYNTHETIC-cursor")
    #expect(!DetailRepliesEmptyState.hasMore(in: state))
    state.cursors[.bottom] = cursor
    #expect(DetailRepliesEmptyState.hasMore(in: state))
    state.loads[.append] = .exhausted
    #expect(!DetailRepliesEmptyState.hasMore(in: state))
    for (position, direction) in [
      (CursorPosition.gap("gap"), LoadDirection.middle("gap")),
      (.showMore("module"), .module("module")),
    ] {
      state.cursors[position] = cursor
      #expect(DetailRepliesEmptyState.hasMore(in: state))
      state.loads[direction] = .exhausted
      #expect(!DetailRepliesEmptyState.hasMore(in: state))
    }
    state.cursors[.unknown("SYNTHETIC-future")] = cursor
    #expect(DetailRepliesEmptyState.hasMore(in: state))
  }
  func post(
    _ id: String, parent: String? = nil, hidden: Bool = false, replies: Int? = 2,
    available: Bool = true
  ) -> PostRowModel {
    var value = PostRowModel(
      id: PostIdentity(postID: id), owner: owner, revision: 1, author: nil,
      text: AttributedString(id), createdAt: nil, counts: replies.map { [.replies: $0] } ?? [:],
      media: [], quote: nil, repostedBy: nil, article: nil, available: available)
    value.replyTo = parent.map { PostIdentity(postID: $0) }
    if hidden { value.filtered = FilterNotice(rule: "Local", source: "text", summary: "Local") }
    return value
  }
  @Test func ancestorsAreContextWhileVisibleDescendantsPreventAnEmptyClaim() {
    let focal = PostIdentity(postID: "focus")
    let context = [post("root"), post("focus", parent: "root")]
    func resolve(
      _ posts: [PostRowModel], fresh: Bool = true, loading: Bool = false,
      failed: Bool = false, incomplete: Bool = false, revealed: Set<String> = []
    ) -> DetailRepliesEmptyState? {
      DetailRepliesEmptyState.resolve(
        focal: focal, posts: posts, fresh: fresh, loading: loading,
        failed: failed, incomplete: incomplete, revealed: revealed)
    }
    #expect(resolve(context) == .notReturned)
    #expect(resolve([post("focus", replies: 0)]) == .noReplies)
    #expect(resolve([post("focus", replies: nil)]) == .notReturned)
    #expect(
      resolve([post("focus", replies: 0), post("deleted", parent: "focus", available: false)])
        == .notReturned)
    #expect(resolve(context, fresh: false) == nil)
    #expect(resolve(context, loading: true) == nil)
    #expect(resolve(context, failed: true) == nil)
    #expect(resolve(context, incomplete: true) == .partial)
    #expect(resolve([post("root")]) == nil)
    #expect(resolve(context + [post("direct", parent: "focus")]) == nil)
    let hidden = context + [post("direct", parent: "focus", hidden: true)]
    #expect(resolve(hidden) == .filtered)
    #expect(resolve(hidden, revealed: ["direct"]) == nil)
    #expect(resolve(hidden + [post("nested", parent: "direct")]) == nil)
    #expect(resolve(context + [post("unknown-relationship")]) == nil)
  }
}
