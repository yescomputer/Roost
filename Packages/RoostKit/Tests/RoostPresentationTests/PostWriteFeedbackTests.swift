import Foundation
import RoostApplication
import RoostDomain
import RoostIdentity
import RoostLive
import RoostProtocol
import RoostText
import SwiftUI
import Testing

@testable import RoostUI

@MainActor struct PostWriteFeedbackTests {
  let owner = AccountRef(id: AccountID(userID: "feedback-owner"), sessionGeneration: 1)
  let root = PostIdentity(postID: "root")
  let reply = PostIdentity(postID: "reply")
  let quote = PostIdentity(postID: "quote")
  @Test func localCopySuccessAndFailureHaveDistinctScopedNotices() {
    let saved = PostResultNotice(localCopy: .init(saved: true), owner: owner, tab: .lists)
    let failed = PostResultNotice(localCopy: .init(saved: false), owner: owner, tab: .lists)
    #expect(saved.kind == .localCopy && failed.kind == .localCopyFailed)
    #expect(saved.title == "Local copy saved")
    #expect(failed.title == "The local copy could not be saved. Try again.")
    #expect(saved.post == nil && failed.post == nil)
    #expect(saved.visible(owner: owner, tab: .lists))
    #expect(!failed.visible(owner: owner, tab: .home))
    #expect(!saved.visible(owner: AccountRef(id: owner.id, sessionGeneration: 2), tab: .lists))
  }

  @Test func publishedXDraftShowsTheConfirmedPostAndNeverUsesTheDraftID() throws {
    let draft = Draft(owner: owner.id, target: .newPost, text: "Synthetic publication")
    var receipt = UnsentPublication(
      owner: owner, draftID: draft.id,
      operation: .publishDraft("SYNTHETIC-source"), content: .text(draft.text), baselineIDs: nil)
    receipt.phase = .confirmed
    receipt.publishedPost = PostIdentity(postID: "SYNTHETIC-published")
    let snapshot = UnsentTaskSnapshot(
      draft: draft, receipt: receipt, outcome: .confirmed, dispatched: true)
    let notice = try #require(PostResultNotice(unsent: snapshot, owner: owner, tab: .lists))
    #expect(notice.kind == .post && notice.post?.postID == "SYNTHETIC-published")
    receipt.publishedPost = nil
    let noID = UnsentTaskSnapshot(
      draft: draft, receipt: receipt, outcome: .confirmed, dispatched: true)
    #expect(try #require(PostResultNotice(unsent: noID, owner: owner, tab: .lists)).post == nil)
    let unknown = UnsentTaskSnapshot(
      draft: draft, receipt: receipt, outcome: .unknown, dispatched: true)
    #expect(PostResultNotice(unsent: unknown, owner: owner, tab: .lists) == nil)
  }

  func query(_ id: PostIdentity, owner: AccountRef? = nil) -> QueryIdentity {
    QueryIdentity(account: (owner ?? self.owner).id, timeline: .post, owner: id.postID)
  }
  @Test func confirmedContentSeedsDetailWithoutClaimingAFreshReadAndRejectsAnOldSession()
    async throws
  {
    let store = TimelineStore()
    let binding = try await store.bind(slotID: UUID(), query: query(root), account: owner)
    var post = PostPatch(id: root)
    post.author = .value(UserIdentity(userID: owner.id.userID))
    post.content = .value(
      .plain(
        TextDocument(rawText: "Synthetic confirmed post", textRevision: "1", indexUnit: .utf16)))
    var delta = EntityDelta()
    delta.posts = [post]
    try await store.seedCreatedPost(root, entities: delta, owner: owner)
    #expect(try await store.seedEntityPage(binding))
    let snapshot = try await store.snapshot(binding)
    #expect(snapshot.state.lastRefresh == nil && snapshot.state.lastRead == nil)
    let rows = try await TimelineProjector().project(snapshot).flatMap(\.children)
    guard case .post(let shown) = try #require(rows.first).content else {
      Issue.record("Confirmed post was not shown")
      return
    }
    #expect(shown.id == root && shown.available)
    #expect(shown.text.map { String($0.characters) } == "Synthetic confirmed post")
    await #expect(throws: OwnershipError.self) {
      try await store.seedCreatedPost(
        root, entities: delta,
        owner: AccountRef(id: owner.id, sessionGeneration: 0))
    }
    try await store.applyPostDeletion(root, account: owner)
    try await store.seedCreatedPost(root, entities: delta, owner: owner)
    #expect(try await store.snapshot(binding).posts[root]?.post.content == nil)
  }
  @Test func replyAndQuoteAdvanceOnlyTheirTargetAndTheOwnProfile() {
    let updates = PostManagementUpdates()
    updates.retain([owner])
    updates.published(reply, target: .reply(root), owner: owner)
    #expect(updates.version(query(root), owner: owner) == 1)
    #expect(updates.version(query(quote), owner: owner) == 0)
    #expect(updates.publishedReply(for: query(root), owner: owner, visible: []) == reply)
    #expect(updates.publishedReply(for: query(root), owner: owner, visible: [reply]) == nil)
    updates.published(quote, target: .quote(root), owner: owner)
    #expect(updates.version(query(root), owner: owner) == 2)
    let profile = QueryIdentity(account: owner.id, timeline: .user, owner: owner.id.userID)
    #expect(updates.version(profile, owner: owner) == 2)
  }
  @Test func deletionRefreshesRelatedPostsOnceAndRemovesThePublishedReplyLink() {
    let updates = PostManagementUpdates()
    updates.retain([owner])
    updates.published(reply, target: .reply(root), owner: owner)
    updates.deleted(reply, replyTo: root, quote: root, owner: owner)
    #expect(updates.version(query(root), owner: owner) == 2)
    #expect(updates.version(query(reply), owner: owner) == 1)
    #expect(updates.version(query(quote), owner: owner) == 0)
    #expect(updates.publishedReply(for: query(root), owner: owner, visible: []) == nil)
    updates.deleted(quote, replyTo: nil, quote: root, owner: owner)
    #expect(updates.version(query(root), owner: owner) == 3)
  }
  @Test func oldSessionsAndOtherAccountsCannotChangeOrReadTheFeedback() {
    let updates = PostManagementUpdates()
    let other = AccountRef(id: AccountID(userID: "other"), sessionGeneration: 1)
    updates.retain([owner, other])
    updates.published(reply, target: .reply(root), owner: owner)
    #expect(updates.version(query(root, owner: other), owner: other) == 0)
    #expect(updates.publishedReply(for: query(root), owner: other, visible: []) == nil)
    let replacement = AccountRef(id: owner.id, sessionGeneration: 2)
    updates.retain([replacement, other])
    updates.published(reply, target: .reply(root), owner: owner)
    updates.deleted(reply, replyTo: root, quote: quote, owner: owner)
    #expect(updates.version(query(root), owner: replacement) == 0)
    #expect(updates.publishedReply(for: query(root), owner: replacement, visible: []) == nil)
  }
  @Test func resultNoticesKeepTheirKindAndSourceTabAndExactSession() {
    #expect(PostResultNotice(owner: owner, tab: .home, kind: .thread).title == "Thread posted")
    #expect(PostResultNotice(owner: owner, tab: .home, target: .newPost, post: root).kind == .post)
    #expect(
      PostResultNotice(owner: owner, tab: .home, target: .reply(root), post: reply).kind == .reply)
    let notice = PostResultNotice(owner: owner, tab: .lists, target: .quote(root), post: quote)
    #expect(notice.kind == .quote && notice.visible(owner: owner, tab: .lists))
    #expect(!notice.visible(owner: owner, tab: .home))
    #expect(!notice.visible(owner: AccountRef(id: owner.id, sessionGeneration: 2), tab: .lists))
    #expect(PostResultNotice(owner: owner, tab: .home, kind: .deleted).post == nil)
  }
  @Test func zeroOnlyCountsDoNotCreateAQuoteStatsRow() {
    func post(_ counts: [PostCount: Int]) -> PostRowModel {
      PostRowModel(
        id: root, owner: owner, revision: 1, author: nil, text: nil,
        createdAt: nil, counts: counts, media: [], quote: nil, repostedBy: nil,
        article: nil, available: true)
    }
    #expect(post([.quotes: 0, .likes: 0, .reposts: 0]).visibleQuoteCount == nil)
    #expect(post([:]).visibleQuoteCount == nil)
    #expect(post([.quotes: 2]).visibleQuoteCount == 2)
  }
  @Test func confirmedUnsentSavesUseScopedNoticesAndUnknownResultsStaySilent() throws {
    let date = Date(timeIntervalSince1970: 1_800_604_800)
    let operations: [(UnsentOperation, PostResultNotice.Kind)] = [
      (.createDraft, .xDraft), (.editDraft("SYNTHETIC-draft"), .xDraft),
      (.createScheduled(1_800_604_800), .scheduled(date)),
      (.editScheduled("SYNTHETIC-scheduled", 1_800_604_800), .scheduled(date)),
    ]
    for (operation, expected) in operations {
      let draft = Draft(owner: owner.id, target: .newPost, text: "SYNTHETIC saved note")
      var receipt = UnsentPublication(
        owner: owner, draftID: draft.id, operation: operation, content: .text(draft.text),
        baselineIDs: [])
      receipt.phase = .confirmed
      receipt.dispatched = true
      receipt.remoteID = "SYNTHETIC-object"
      let snapshot = UnsentTaskSnapshot(
        draft: draft, receipt: receipt, outcome: .confirmed, dispatched: true)
      let notice = try #require(PostResultNotice(unsent: snapshot, owner: owner, tab: .home))
      #expect(notice.kind == expected && notice.post == nil)
      #expect(notice.visible(owner: owner, tab: .home))
      #expect(!notice.visible(owner: owner, tab: .lists))
      let replacement = AccountRef(id: owner.id, sessionGeneration: 2)
      #expect(PostResultNotice(unsent: snapshot, owner: replacement, tab: .home) == nil)
      let other = AccountRef(id: AccountID(userID: "other"), sessionGeneration: 1)
      #expect(PostResultNotice(unsent: snapshot, owner: other, tab: .home) == nil)
      let unknown = UnsentTaskSnapshot(
        draft: draft, receipt: receipt, outcome: .unknown, dispatched: true)
      #expect(PostResultNotice(unsent: unknown, owner: owner, tab: .home) == nil)
      receipt = UnsentPublication(
        owner: owner, draftID: draft.id, operation: .deleteDrafts(["SYNTHETIC-object"]),
        content: .text(draft.text), baselineIDs: [])
      let deletion = UnsentTaskSnapshot(
        draft: draft, receipt: receipt, outcome: .confirmed, dispatched: true)
      #expect(PostResultNotice(unsent: deletion, owner: owner, tab: .home) == nil)
    }
  }
}
