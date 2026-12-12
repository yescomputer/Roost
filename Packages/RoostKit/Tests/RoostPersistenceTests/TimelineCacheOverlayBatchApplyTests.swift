import Foundation
import RoostIdentity
import RoostText
import Testing

@testable import RoostDomain
@testable import RoostPersistence

@Suite("TimelineCacheOverlay batch apply")
struct TimelineCacheOverlayBatchApplyTests {
  private let account = AccountID(userID: "batch-owner")
  private var actor: UserIdentity {
    UserIdentity(provider: account.provider, userID: account.userID)
  }
  private let baseTime = Date(timeIntervalSince1970: 1_700_000_000)
  private let storeA = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
  private let storeB = UUID(uuidString: "22222222-2222-4222-8222-222222222222")!

  private func padded(_ index: Int) -> String {
    let raw = String(index)
    return raw.count >= 3 ? raw : String(repeating: "0", count: 3 - raw.count) + raw
  }

  private func plain(_ text: String) -> PostContent {
    .plain(TextDocument(rawText: text, textRevision: "rev-\(text)", indexUnit: .unicodeScalar))
  }

  private func makeProjection(
    id: PostIdentity,
    author: UserIdentity,
    account: AccountID? = nil,
    text: String = "body",
    repost: PostReference? = nil,
    counts: [PostCount: Int] = [.likes: 3, .reposts: 2],
    fields: [PostViewerField: Bool] = [.liked: false, .reposted: true],
    viewerRevision: UInt64 = 1,
    version: PostProjectionVersion? = nil
  ) -> PostProjection {
    var post = PostRecord(id: id)
    post.author = author
    post.content = plain(text)
    post.repost = repost
    post.counts = counts
    var viewer = ViewerState(account: account ?? self.account)
    viewer.revision = viewerRevision
    viewer.fields = fields
    return PostProjection(post: post, viewer: viewer, version: version)
  }

  private func makeUser(id: UserIdentity, name: String, fetchedAt: Date?) -> UserRecord {
    var user = UserRecord(id: id)
    user.name = name
    user.fetchedAt = fetchedAt
    return user
  }

  private func makeRelationship(
    user: UserIdentity,
    account: AccountID? = nil,
    fields: [RelationshipField: Bool],
    fetchedAt: Date?,
    revision: UInt64 = 1
  ) -> UserRelationship {
    var value = UserRelationship(account: account ?? self.account, user: user)
    value.fields = fields
    value.fetchedAt = fetchedAt
    value.revision = revision
    return value
  }

  private func makeArchive(
    query: QueryIdentity,
    entries: [TimelineEntry],
    posts: [PostProjection],
    users: [UserRecord],
    relationships: [UserRelationship] = [],
    removedReposts: Set<PostIdentity> = [],
    deletedPosts: Set<PostIdentity> = [],
    deletedLists: Set<String> = [],
    unreadEntries: [String: Bool] = [:],
    viewport: ViewportAnchor? = nil,
    fetchedAt: Date? = nil,
    cursors: [CursorPosition: TimelineCursor] = [.bottom: TimelineCursor(token: "bottom")]
  ) -> TimelineArchive {
    var state = TimelineState(query: query)
    state.entries = entries
    state.cursors = cursors
    state.unreadEntries = unreadEntries
    state.viewport = viewport
    state.fetchedAt = fetchedAt ?? baseTime
    let binding = TimelineBinding(
      slotID: UUID(uuidString: "33333333-3333-4333-8333-333333333333")!,
      identity: UUID(uuidString: "44444444-4444-4444-8444-444444444444")!,
      query: query,
      account: AccountRef(id: query.account, sessionGeneration: 1))
    return TimelineArchive(
      snapshot: TimelineSnapshot(
        binding: binding,
        state: state,
        posts: Dictionary(uniqueKeysWithValues: posts.map { ($0.post.id, $0) }),
        users: Dictionary(uniqueKeysWithValues: users.map { ($0.id, $0) }),
        relationships: Dictionary(uniqueKeysWithValues: relationships.map { ($0.user, $0) }),
        removedReposts: removedReposts,
        deletedPosts: deletedPosts,
        deletedLists: deletedLists))
  }

  /// Faithful sequential reference implementation of pre-batch `TimelineCacheOverlay.apply`.
  private func referenceApply(
    _ overlay: TimelineCacheOverlay,
    to archive: TimelineArchive,
    pageRevision: UInt64,
    includingConfirmedFacts: Bool = false
  ) throws -> TimelineArchive? {
    let query = archive.query
    guard query.account == overlay.account else { throw TimelineCacheError.wrongOwner }
    guard pageRevision <= overlay.revision else { return nil }
    if query.timeline == .listMembers, let list = query.owner,
      let update = overlay.listUpdates[list], pageRevision < update.revision,
      !overlay.deletedLists.contains(list)
    {
      return nil
    }
    var result = archive
    let postIDs = Set(archive.posts.map { $0.post.id })
    if includingConfirmedFacts || pageRevision < overlay.revision {
      result = try result.applyingPostInteractions(
        Dictionary(
          uniqueKeysWithValues: postIDs.compactMap { id in
            overlay.interactions[id].map { (id, $0.projection) }
          }))
      for id in postIDs {
        if let removal = overlay.removals[id] {
          result = result.applyingRepostRemoval(removal.confirmation)
        }
      }
      for user in archive.users {
        if let value = overlay.relationships[user.id] {
          result = try result.replacingRelationship(value)
        }
      }
      if let ownProfile = overlay.ownProfile {
        result = result.replacingUser(ownProfile)
      }
    }
    result = result.retiringReposts(overlay.removedReposts)
      .applyingPostDeletions(overlay.deletedPosts)
      .applyingListChanges(
        deleted: overlay.deletedLists, updated: overlay.listUpdates.mapValues(\.summary))
    for (post, change) in overlay.management where pageRevision < change.revision {
      let ownProfile =
        change.profileRevision.map { pageRevision < $0 } == true
        && [TimelineKind.user, .userName].contains(query.timeline)
        && (query.owner == overlay.account.userID
          || archive.entries.contains { entry in
            guard entry.id.entryID == ProfileHeaderEntry.entryID,
              case .item(.user(let user)) = entry.content
            else { return false }
            return user.userID == overlay.account.userID
          })
      let conversation =
        [TimelineKind.post, .hiddenReplies].contains(query.timeline)
        && (query.owner == post.postID || postIDs.contains(post))
      if ownProfile || conversation {
        result = result.requiringRefresh()
      }
    }
    return result
  }

  private func buildSmallMixedFixture(
    query: QueryIdentity,
    extraHeaderUser: UserIdentity? = nil
  ) -> (TimelineArchive, TimelineCacheOverlay) {
    let otherAuthor = UserIdentity(userID: "other-author")
    let thirdAuthor = UserIdentity(userID: "third-author")
    let p1 = PostIdentity(postID: "p-01")
    let p2 = PostIdentity(postID: "p-02")
    let p3 = PostIdentity(postID: "p-03")
    let p4 = PostIdentity(postID: "p-04")
    let pRepostRecord = PostIdentity(postID: "p-repost-record")
    let pOtherRepostRecord = PostIdentity(postID: "p-other-repost-record")
    let pDeleted = PostIdentity(postID: "p-deleted")
    let pOffPage = PostIdentity(postID: "p-off-page")

    var entries: [TimelineEntry] = []
    if let headerUser = extraHeaderUser {
      entries.append(
        TimelineEntry(
          id: EntryIdentity(query: query, entryID: ProfileHeaderEntry.entryID),
          sortIndex: "999", content: .item(.user(headerUser))))
    }
    entries.append(contentsOf: [
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "e-p1"), sortIndex: "100",
        content: .item(
          .post(
            .present(p1),
            repost: RepostContext(
              outerPost: PostIdentity(postID: "outer-item-p1"), actor: actor,
              original: .present(p1))))),
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "e-module"), sortIndex: "090",
        content: .module([
          TimelineModuleItem(
            id: "child-own-tombstone",
            content: .post(
              .tombstone(PostIdentity(postID: "outer-mod-p2"), text: "gone"),
              repost: RepostContext(
                outerPost: PostIdentity(postID: "outer-mod-p2"), actor: actor,
                original: .tombstone(p2, text: "orig")))),
          TimelineModuleItem(
            id: "child-other-actor",
            content: .post(
              .present(p2),
              repost: RepostContext(
                outerPost: PostIdentity(postID: "outer-other-actor"), actor: otherAuthor,
                original: .present(p2)))),
          TimelineModuleItem(
            id: "child-list",
            content: .list(
              ListSummary(id: "list-updated", name: "Old", isMember: true))),
        ])),
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "e-p2"), sortIndex: "085",
        content: .item(.post(.present(p2), repost: nil))),
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "e-p3"), sortIndex: "080",
        content: .item(.post(.present(p3), repost: nil))),
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "e-p4"), sortIndex: "075",
        content: .item(.post(.present(p4), repost: nil))),
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "e-repost-rec"), sortIndex: "070",
        content: .item(.post(.present(pRepostRecord), repost: nil))),
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "e-other-repost-rec"), sortIndex: "065",
        content: .item(.post(.present(pOtherRepostRecord), repost: nil))),
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "e-deleted"), sortIndex: "060",
        content: .item(.post(.present(pDeleted), repost: nil))),
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "e-list-del"), sortIndex: "050",
        content: .item(.list(ListSummary(id: "list-deleted", name: "Remove me")))),
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "e-user"), sortIndex: "040",
        content: .item(.user(thirdAuthor))),
    ])

    let posts = [
      makeProjection(
        id: p1, author: otherAuthor, counts: [.likes: 10, .reposts: 5],
        fields: [.liked: false, .reposted: true],
        version: PostProjectionVersion(store: storeA, revision: 3)),
      makeProjection(
        id: p2, author: otherAuthor, counts: [.likes: 2, .reposts: 4],
        fields: [.liked: true, .reposted: true],
        version: PostProjectionVersion(store: storeA, revision: 10)),
      makeProjection(
        id: p3, author: actor, counts: [.likes: 7, .reposts: 1],
        fields: [.liked: true, .reposted: true],
        version: PostProjectionVersion(store: storeA, revision: 5)),
      makeProjection(
        id: p4, author: thirdAuthor, counts: [.likes: 1, .reposts: 9],
        fields: [.reposted: true], version: PostProjectionVersion(store: storeA, revision: 2)),
      makeProjection(
        id: pRepostRecord, author: actor, repost: .tombstone(p3, text: "gone"),
        counts: [:], fields: [:]),
      makeProjection(
        id: pOtherRepostRecord, author: otherAuthor, repost: .present(p3),
        counts: [:], fields: [:]),
      makeProjection(id: pDeleted, author: otherAuthor, text: "secret body"),
    ]
    let users = [
      makeUser(id: actor, name: "Owner Before", fetchedAt: baseTime),
      makeUser(id: otherAuthor, name: "Other", fetchedAt: baseTime),
      makeUser(id: thirdAuthor, name: "Third", fetchedAt: baseTime),
    ]
    let relationships = [
      makeRelationship(
        user: otherAuthor, fields: [.following: true, .muted: false],
        fetchedAt: baseTime.addingTimeInterval(10), revision: 2)
    ]

    let archive = makeArchive(
      query: query,
      entries: entries,
      posts: posts,
      users: users,
      relationships: relationships,
      unreadEntries: ["e-p1": true, "e-list-del": true],
      viewport: ViewportAnchor(entryID: "e-list-del", offset: 8),
      fetchedAt: baseTime)

    var overlay = TimelineCacheOverlay(account: account)
    overlay.revision = 5
    overlay.interactions[p1] = TimelineCacheOverlay.Interaction(
      action: .like,
      projection: TimelineCacheOverlay.compact(
        makeProjection(
          id: p1, author: otherAuthor, counts: [.likes: 11, .reposts: 5],
          fields: [.liked: true, .reposted: true], viewerRevision: 4,
          version: PostProjectionVersion(store: storeA, revision: 4))))
    // Stale same-store interaction for p2 (revision 9 < 10) must be ignored.
    overlay.interactions[p2] = TimelineCacheOverlay.Interaction(
      action: .like,
      projection: TimelineCacheOverlay.compact(
        makeProjection(
          id: p2, author: otherAuthor, counts: [.likes: 99],
          fields: [.liked: false], viewerRevision: 9,
          version: PostProjectionVersion(store: storeA, revision: 9))))
    overlay.removals[p1] = TimelineCacheOverlay.Removal(
      original: p1, outerPosts: [PostIdentity(postID: "outer-extra-p1")], repostCount: 4,
      version: PostProjectionVersion(store: storeA, revision: 6))
    // Same-store older removal for p2 (revision 8 < 10): keeps post projection, still retires outerPosts.
    overlay.removals[p2] = TimelineCacheOverlay.Removal(
      original: p2, outerPosts: [PostIdentity(postID: "outer-extra-p2")], repostCount: 0,
      version: PostProjectionVersion(store: storeA, revision: 8))
    // Different-store removal for p3 with lower revision still applies; nil repostCount clears count.
    overlay.removals[p3] = TimelineCacheOverlay.Removal(
      original: p3, outerPosts: [], repostCount: nil,
      version: PostProjectionVersion(store: storeB, revision: 1))
    // Nil version removal for p4 applies and preserves p4's existing version.
    overlay.removals[p4] = TimelineCacheOverlay.Removal(
      original: p4, outerPosts: [PostIdentity(postID: "outer-extra-p4")], repostCount: 8,
      version: nil)
    // Off-page removal must NOT be applied to this page.
    overlay.removals[pOffPage] = TimelineCacheOverlay.Removal(
      original: pOffPage, outerPosts: [PostIdentity(postID: "outer-off-page-only")],
      repostCount: 0, version: nil)
    // Stale relationship for otherAuthor (baseTime < baseTime + 10) must not resurrect old fields.
    overlay.relationships[otherAuthor] = makeRelationship(
      user: otherAuthor, fields: [.muted: true], fetchedAt: baseTime, revision: 1)
    // New relationship for thirdAuthor and actor.
    overlay.relationships[thirdAuthor] = makeRelationship(
      user: thirdAuthor, fields: [.blocked: true], fetchedAt: baseTime.addingTimeInterval(20),
      revision: 3)
    overlay.relationships[actor] = makeRelationship(
      user: actor, fields: [.following: false], fetchedAt: nil, revision: 4)
    overlay.ownProfile = makeUser(
      id: actor, name: "Owner After", fetchedAt: baseTime.addingTimeInterval(5))
    overlay.removedReposts = [PostIdentity(postID: "pre-retired")]
    overlay.deletedPosts = [pDeleted]
    overlay.deletedLists = ["list-deleted"]
    overlay.listUpdates["list-updated"] = TimelineCacheOverlay.ListUpdate(
      summary: ListSummary(id: "list-updated", name: "Renamed"),
      confirmedAt: baseTime.addingTimeInterval(2), revision: 4)
    overlay.management[p1] = TimelineCacheOverlay.Management(profileRevision: 4, revision: 4)
    return (archive, overlay)
  }

  @Test func referenceEquivalenceAcrossOverlayModesAndTimelines() throws {
    let queries: [(QueryIdentity, UserIdentity?)] = [
      (QueryIdentity(account: account, timeline: .home), nil),
      (QueryIdentity(account: account, timeline: .user, owner: account.userID), nil),
      (QueryIdentity(account: account, timeline: .user, owner: "someone-else"), nil),
      (QueryIdentity(account: account, timeline: .userName, owner: "handle"), actor),
      (
        QueryIdentity(account: account, timeline: .userName, owner: "other-handle"),
        UserIdentity(userID: "someone-else")
      ),
      (QueryIdentity(account: account, timeline: .post, owner: "p-01"), nil),
      (QueryIdentity(account: account, timeline: .post, owner: "unrelated-root"), nil),
      (QueryIdentity(account: account, timeline: .hiddenReplies, owner: "p-01"), nil),
      (QueryIdentity(account: account, timeline: .list, owner: "list-deleted"), nil),
      (QueryIdentity(account: account, timeline: .list, owner: "list-updated"), nil),
      (QueryIdentity(account: account, timeline: .listMembers, owner: "list-updated"), nil),
      (QueryIdentity(account: account, timeline: .listMembers, owner: "list-deleted"), nil),
    ]
    let modes: [(UInt64, Bool)] = [
      (0, false),
      (3, false),
      (5, false),
      (5, true),
      (6, false),
    ]
    for (query, headerUser) in queries {
      let (archive, overlay) = buildSmallMixedFixture(query: query, extraHeaderUser: headerUser)
      for (pageRevision, includingConfirmedFacts) in modes {
        let actual = try overlay.apply(
          archive, pageRevision: pageRevision, includingConfirmedFacts: includingConfirmedFacts)
        let expected = try referenceApply(
          overlay, to: archive, pageRevision: pageRevision,
          includingConfirmedFacts: includingConfirmedFacts)
        #expect(actual == expected)
        if let actual {
          try actual.validate()
        }
      }
    }
  }

  @Test func batchRepostRemovalMatchesSequentialAndRespectsScopeVersionsAndTombstones() throws {
    let query = QueryIdentity(account: account, timeline: .home)
    let otherAuthor = UserIdentity(userID: "other-author")
    let origA = PostIdentity(postID: "orig-a")
    let origB = PostIdentity(postID: "orig-b")
    let origOffPage = PostIdentity(postID: "orig-off-page")
    let repostPostOwn = PostIdentity(postID: "repost-post-own")
    let repostPostOther = PostIdentity(postID: "repost-post-other")
    let selfRepostPost = PostIdentity(postID: "orig-a")

    let entries = [
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "e-a"), sortIndex: "10",
        content: .item(
          .post(
            .present(origA),
            repost: RepostContext(
              outerPost: PostIdentity(postID: "outer-a-own"), actor: actor,
              original: .present(origA))))),
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "e-self-outer"), sortIndex: "09",
        content: .item(
          .post(
            .present(origA),
            repost: RepostContext(
              outerPost: origA, actor: actor, original: .present(origA))))),
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "e-nil-actor"), sortIndex: "08",
        content: .item(
          .post(
            .present(origA),
            repost: RepostContext(
              outerPost: PostIdentity(postID: "outer-a-nil-actor"), actor: nil,
              original: .present(origA))))),
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "e-mod"), sortIndex: "07",
        content: .module([
          TimelineModuleItem(
            id: "c-tombstone",
            content: .post(
              .tombstone(PostIdentity(postID: "outer-b-tombstone"), text: "removed"),
              repost: RepostContext(
                outerPost: PostIdentity(postID: "outer-b-tombstone"), actor: actor,
                original: .tombstone(origB, text: "gone")))),
          TimelineModuleItem(
            id: "c-other",
            content: .post(
              .present(origB),
              repost: RepostContext(
                outerPost: PostIdentity(postID: "outer-b-other"), actor: otherAuthor,
                original: .present(origB)))),
          TimelineModuleItem(
            id: "c-off-page",
            content: .post(
              .present(origOffPage),
              repost: RepostContext(
                outerPost: PostIdentity(postID: "outer-off-page-entry"), actor: actor,
                original: .present(origOffPage)))),
        ])),
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "e-b"), sortIndex: "06",
        content: .item(.post(.present(origB), repost: nil))),
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "e-rec-own"), sortIndex: "05",
        content: .item(.post(.present(repostPostOwn), repost: nil))),
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "e-rec-other"), sortIndex: "04",
        content: .item(.post(.present(repostPostOther), repost: nil))),
    ]

    let posts = [
      makeProjection(
        id: selfRepostPost, author: actor, repost: .present(origA),
        counts: [.reposts: 5], fields: [.reposted: true],
        version: PostProjectionVersion(store: storeA, revision: 4)),
      makeProjection(
        id: origB, author: otherAuthor, counts: [.reposts: 7], fields: [.reposted: true],
        version: PostProjectionVersion(store: storeA, revision: 10)),
      makeProjection(id: repostPostOwn, author: actor, repost: .tombstone(origB, text: "tomb")),
      makeProjection(id: repostPostOther, author: otherAuthor, repost: .present(origB)),
    ]
    let users = [
      makeUser(id: actor, name: "Owner", fetchedAt: baseTime),
      makeUser(id: otherAuthor, name: "Other", fetchedAt: baseTime),
    ]
    let archive = makeArchive(query: query, entries: entries, posts: posts, users: users)

    // Duplicate removals for origA (second is stale in same store), plus stale same-store origB.
    var r1 = ConfirmedRepostRemoval(
      original: origA, outerPosts: [PostIdentity(postID: "extra-a-1")], repostCount: 4)
    r1.version = PostProjectionVersion(store: storeA, revision: 6)
    var r2 = ConfirmedRepostRemoval(
      original: origA, outerPosts: [PostIdentity(postID: "extra-a-2")], repostCount: 1)
    r2.version = PostProjectionVersion(store: storeA, revision: 5)
    var r3 = ConfirmedRepostRemoval(
      original: origB, outerPosts: [PostIdentity(postID: "extra-b")], repostCount: 0)
    r3.version = PostProjectionVersion(store: storeA, revision: 9)

    let batch = [r1, r2, r3]
    let batched = archive.applyingRepostRemovals(batch)
    let sequential = batch.reduce(archive) { $0.applyingRepostRemoval($1) }
    #expect(batched == sequential)
    let expectedRetired: Set<PostIdentity> = [
      PostIdentity(postID: "outer-a-own"),
      PostIdentity(postID: "extra-a-1"),
      PostIdentity(postID: "extra-a-2"),
      PostIdentity(postID: "outer-b-tombstone"),
      PostIdentity(postID: "extra-b"),
      repostPostOwn,
    ]
    #expect(batched.removedReposts == expectedRetired)
    let updatedA = try #require(batched.posts.first { $0.post.id == origA })
    #expect(updatedA.viewer.fields[.reposted] == false)
    #expect(updatedA.post.counts[.reposts] == 4)
    #expect(updatedA.version == PostProjectionVersion(store: storeA, revision: 6))
    let untouchedB = try #require(batched.posts.first { $0.post.id == origB })
    #expect(untouchedB.viewer.fields[.reposted] == true)
    #expect(untouchedB.post.counts[.reposts] == 7)

    // Overlay only processes originals present in archive.posts, never off-page originals.
    var overlay = TimelineCacheOverlay(account: account)
    overlay.revision = 1
    overlay.removals[origOffPage] = TimelineCacheOverlay.Removal(
      original: origOffPage, outerPosts: [PostIdentity(postID: "outer-off-page-extra")],
      repostCount: 0, version: nil)
    let overlaid = try #require(try overlay.apply(archive, pageRevision: 0))
    #expect(overlaid.removedReposts == nil)

    // Interaction runs before removal on the same post and guards older same-store removal.
    var mixedOverlay = TimelineCacheOverlay(account: account)
    mixedOverlay.revision = 2
    mixedOverlay.interactions[origA] = TimelineCacheOverlay.Interaction(
      action: .repost,
      projection: TimelineCacheOverlay.compact(
        makeProjection(
          id: origA, author: actor, counts: [.likes: 3, .reposts: 9],
          fields: [.liked: true, .reposted: true], viewerRevision: 10,
          version: PostProjectionVersion(store: storeA, revision: 10))))
    mixedOverlay.removals[origA] = TimelineCacheOverlay.Removal(
      original: origA, outerPosts: [PostIdentity(postID: "outer-a-old")], repostCount: 2,
      version: PostProjectionVersion(store: storeA, revision: 8))
    let mixedActual = try #require(try mixedOverlay.apply(archive, pageRevision: 0))
    let mixedExpected = try #require(try referenceApply(mixedOverlay, to: archive, pageRevision: 0))
    #expect(mixedActual == mixedExpected)
    let postAfterMixed = try #require(mixedActual.posts.first { $0.post.id == origA })
    #expect(postAfterMixed.viewer.fields[.reposted] == true)
    #expect(postAfterMixed.post.counts[.reposts] == 9)
    #expect(mixedActual.removedReposts?.contains(PostIdentity(postID: "outer-a-old")) == true)
  }

  @Test func batchRelationshipReplacementMatchesSequentialAndPreservesNilPartialMergeAndFetchedAt()
    throws
  {
    let query = QueryIdentity(account: account, timeline: .home)
    let uA = UserIdentity(userID: "user-a")
    let uB = UserIdentity(userID: "user-b")
    let uC = UserIdentity(userID: "user-c")
    let uD = UserIdentity(userID: "user-d")
    let uAbsent = UserIdentity(userID: "user-absent")

    let entries = [uC, uA, uB, uD].enumerated().map { index, user in
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "u-\(index)"), sortIndex: "\(index)",
        content: .item(.user(user)))
    }
    let users = [uC, uA, uB, uD].map { makeUser(id: $0, name: $0.userID, fetchedAt: baseTime) }
    let nilRelArchive = makeArchive(query: query, entries: entries, posts: [], users: users)
    #expect(nilRelArchive.relationships == nil)

    // No matching users keeps relationships nil.
    let noMatch = try nilRelArchive.replacingRelationships([
      makeRelationship(user: uAbsent, fields: [.muted: true], fetchedAt: baseTime)
    ])
    #expect(noMatch.relationships == nil)
    #expect(try nilRelArchive.replacingRelationships([]) == nilRelArchive)

    // Seed partial existing relationships for uA and uB; uC and uD start absent.
    let seededArchive = makeArchive(
      query: query, entries: entries, posts: [], users: users,
      relationships: [
        makeRelationship(
          user: uA, fields: [.following: true, .muted: false],
          fetchedAt: baseTime.addingTimeInterval(10), revision: 2),
        makeRelationship(
          user: uB, fields: [.following: false],
          fetchedAt: baseTime.addingTimeInterval(10), revision: 2),
      ])

    let batch = [
      // uA: older fetchedAt skipped -> no resurrection.
      makeRelationship(
        user: uA, fields: [.muted: true], fetchedAt: baseTime.addingTimeInterval(5), revision: 9),
      // uA: equal fetchedAt merges partial field, preserves .following: true.
      makeRelationship(
        user: uA, fields: [.blocked: true], fetchedAt: baseTime.addingTimeInterval(10), revision: 3),
      // uB: nil fetchedAt merges and clears fetchedAt.
      makeRelationship(user: uB, fields: [.muted: true], fetchedAt: nil, revision: 4),
      // uC: new user inserted, then merged with a newer update, then ignores a stale update.
      makeRelationship(
        user: uC, fields: [.following: true], fetchedAt: baseTime.addingTimeInterval(1), revision: 1
      ),
      makeRelationship(
        user: uC, fields: [.wantsReposts: false], fetchedAt: baseTime.addingTimeInterval(2),
        revision: 2),
      makeRelationship(
        user: uC, fields: [.following: false], fetchedAt: baseTime, revision: 99),
      // uD: nil fetchedAt first, then non-nil fetchedAt merges and sets fetchedAt.
      makeRelationship(user: uD, fields: [.followedBy: true], fetchedAt: nil, revision: 1),
      makeRelationship(
        user: uD, fields: [.muted: false], fetchedAt: baseTime.addingTimeInterval(3), revision: 2),
      // Absent user ignored.
      makeRelationship(user: uAbsent, fields: [.blocked: true], fetchedAt: baseTime, revision: 1),
    ]

    let batched = try seededArchive.replacingRelationships(batch)
    let sequential = try batch.reduce(seededArchive) { try $0.replacingRelationship($1) }
    #expect(batched == sequential)
    let saved = try #require(batched.relationships)
    #expect(saved.map(\.user) == [uA, uB, uC, uD])
    #expect(saved[0].fields == [.following: true, .muted: false, .blocked: true])
    #expect(saved[0].fetchedAt == baseTime.addingTimeInterval(10) && saved[0].revision == 3)
    #expect(saved[1].fields == [.following: false, .muted: true])
    #expect(saved[1].fetchedAt == nil && saved[1].revision == 4)
    #expect(saved[2].fields == [.following: true, .wantsReposts: false])
    #expect(saved[2].fetchedAt == baseTime.addingTimeInterval(2) && saved[2].revision == 2)
    #expect(saved[3].fields == [.followedBy: true, .muted: false])
    #expect(saved[3].fetchedAt == baseTime.addingTimeInterval(3) && saved[3].revision == 2)
  }

  @Test func ownerAndIdentityValidationAreNeverRelaxed() throws {
    let query = QueryIdentity(account: account, timeline: .home)
    let foreignAccount = AccountID(userID: "foreign-owner")
    let u1 = UserIdentity(userID: "u-1")
    let p1 = PostIdentity(postID: "p-1")
    let archive = makeArchive(
      query: query,
      entries: [
        TimelineEntry(
          id: EntryIdentity(query: query, entryID: "e-1"), sortIndex: "1",
          content: .item(.post(.present(p1), repost: nil)))
      ],
      posts: [makeProjection(id: p1, author: u1)],
      users: [makeUser(id: u1, name: "U1", fetchedAt: baseTime)])

    // Overlay with different account rejects archive.
    let foreignOverlay = TimelineCacheOverlay(account: foreignAccount)
    #expect(throws: TimelineCacheError.wrongOwner) {
      _ = try foreignOverlay.apply(archive, pageRevision: 0)
    }

    // replacingRelationships rejects wrong account even when users is empty or user is absent.
    let emptyUsersArchive = makeArchive(query: query, entries: [], posts: [], users: [])
    let foreignRel = makeRelationship(
      user: UserIdentity(userID: "absent"), account: foreignAccount, fields: [.muted: true],
      fetchedAt: baseTime)
    let validRel = makeRelationship(user: u1, fields: [.muted: true], fetchedAt: baseTime)
    #expect(throws: TimelineError.wrongQuery) {
      _ = try emptyUsersArchive.replacingRelationships([foreignRel])
    }
    #expect(throws: TimelineError.wrongQuery) {
      _ = try archive.replacingRelationships([validRel, foreignRel])
    }

    // Corrupted matched interaction (mismatched post id or foreign viewer account) throws.
    var badIDOverlay = TimelineCacheOverlay(account: account)
    badIDOverlay.revision = 1
    badIDOverlay.interactions[p1] = TimelineCacheOverlay.Interaction(
      action: .like,
      projection: TimelineCacheOverlay.compact(
        makeProjection(id: PostIdentity(postID: "wrong-id"), author: u1)))
    #expect(throws: TimelineError.wrongQuery) {
      _ = try badIDOverlay.apply(archive, pageRevision: 0)
    }

    var badViewerOverlay = TimelineCacheOverlay(account: account)
    badViewerOverlay.revision = 1
    badViewerOverlay.interactions[p1] = TimelineCacheOverlay.Interaction(
      action: .like,
      projection: TimelineCacheOverlay.compact(
        makeProjection(id: p1, author: u1, account: foreignAccount)))
    #expect(throws: TimelineError.wrongQuery) {
      _ = try badViewerOverlay.apply(archive, pageRevision: 0)
    }

    // Corrupted matched relationship (wrong account) throws during overlay.apply.
    var badRelOverlay = TimelineCacheOverlay(account: account)
    badRelOverlay.revision = 1
    badRelOverlay.relationships[u1] = makeRelationship(
      user: u1, account: foreignAccount, fields: [.blocked: true], fetchedAt: baseTime)
    #expect(throws: TimelineError.wrongQuery) {
      _ = try badRelOverlay.apply(archive, pageRevision: 0)
    }
  }

  @Test func emptyChangesNeverSkipRequiredCleanupAndNormalization() throws {
    let query = QueryIdentity(account: account, timeline: .home)
    let pDeleted = PostIdentity(postID: "p-del")
    let pRepost = PostIdentity(postID: "p-rep")
    let author = UserIdentity(userID: "author")
    let baseArchive = makeArchive(
      query: query,
      entries: [
        TimelineEntry(
          id: EntryIdentity(query: query, entryID: "e-empty-mod"), sortIndex: "3",
          content: .module([])),
        TimelineEntry(
          id: EntryIdentity(query: query, entryID: "e-del"), sortIndex: "2",
          content: .item(.post(.present(pDeleted), repost: nil))),
        TimelineEntry(
          id: EntryIdentity(query: query, entryID: "e-rep"), sortIndex: "1",
          content: .item(.post(.present(pRepost), repost: nil))),
      ],
      posts: [
        makeProjection(id: pDeleted, author: author, text: "must be scrubbed"),
        makeProjection(
          id: pRepost, author: actor, text: "reposted copy", repost: .present(pDeleted)),
      ],
      users: [
        makeUser(id: author, name: "Author", fetchedAt: baseTime),
        makeUser(id: actor, name: "Owner Newer", fetchedAt: baseTime.addingTimeInterval(100)),
      ],
      deletedPosts: [pDeleted],
      unreadEntries: ["e-del": true, "e-missing": true, "e-empty-mod": true],
      viewport: ViewportAnchor(entryID: "e-empty-mod", offset: 4))

    // Inject empty non-nil deletedLists/removedReposts via JSON to verify normalization.
    var raw = try #require(
      try JSONSerialization.jsonObject(with: JSONEncoder().encode(baseArchive)) as? [String: Any])
    raw["deletedLists"] = [String]()
    raw["removedReposts"] = [String]()
    let dirtyArchive = try JSONDecoder().decode(
      TimelineArchive.self, from: JSONSerialization.data(withJSONObject: raw))

    // Empty overlay at pageRevision == revision still cleans up empty modules, stale unread/viewport,
    // unscrubbed deletedPosts, and normalizes empty sets.
    let emptyOverlay = TimelineCacheOverlay(account: account)
    let cleaned = try #require(try emptyOverlay.apply(dirtyArchive, pageRevision: 0))
    let expected = try #require(try referenceApply(emptyOverlay, to: dirtyArchive, pageRevision: 0))
    #expect(cleaned == expected)
    #expect(cleaned.entries.map(\.id.entryID) == ["e-del", "e-rep"])
    #expect(cleaned.unreadEntries == ["e-del": true])
    #expect(cleaned.viewport == nil)
    #expect(cleaned.deletedLists == nil)
    #expect(cleaned.removedReposts == nil)
    let scrubbedDeleted = try #require(cleaned.posts.first { $0.post.id == pDeleted })
    #expect(scrubbedDeleted.post.content == nil)
    #expect(scrubbedDeleted.viewer.visibility == .unavailable("deleted"))
    let scrubbedRepost = try #require(cleaned.posts.first { $0.post.id == pRepost })
    #expect(scrubbedRepost.post.content == nil && scrubbedRepost.post.repost == .present(pDeleted))

    // Direct empty calls preserve cleanup semantics and normalize empty sets.
    let afterEmptyInteractions = try dirtyArchive.applyingPostInteractions([:])
    #expect(afterEmptyInteractions.posts.first { $0.post.id == pDeleted }?.post.content == nil)
    let afterEmptyRetire = dirtyArchive.retiringReposts([])
    #expect(afterEmptyRetire.removedReposts == nil)

    // Empty non-nil deletedPosts normalizes to nil; empty non-nil unreadEntries stays empty dict.
    var emptyDictRaw = try #require(
      try JSONSerialization.jsonObject(
        with: JSONEncoder().encode(
          makeArchive(query: query, entries: [], posts: [], users: []))
      ) as? [String: Any])
    emptyDictRaw["deletedPosts"] = [String]()
    emptyDictRaw["unreadEntries"] = [String: Bool]()
    let emptyDictArchive = try JSONDecoder().decode(
      TimelineArchive.self, from: JSONSerialization.data(withJSONObject: emptyDictRaw))
    #expect(emptyDictArchive.applyingPostDeletions([]).deletedPosts == nil)
    #expect(emptyDictArchive.applyingListChanges(deleted: [], updated: [:]).unreadEntries == [:])

    // Stale ownProfile must not overwrite newer profile fetchedAt.
    var staleProfileOverlay = TimelineCacheOverlay(account: account)
    staleProfileOverlay.revision = 1
    staleProfileOverlay.ownProfile = makeUser(
      id: actor, name: "Owner Stale", fetchedAt: baseTime)
    let withProfile = try #require(try staleProfileOverlay.apply(dirtyArchive, pageRevision: 0))
    #expect(withProfile.users.first { $0.id == actor }?.name == "Owner Newer")
  }

  @Test func managementInvalidationHandlesOwnProfileHeaderAndConversations() throws {
    let p1 = PostIdentity(postID: "conv-1")
    let p2 = PostIdentity(postID: "conv-2")
    var overlay = TimelineCacheOverlay(account: account)
    overlay.revision = 5
    overlay.management[p1] = TimelineCacheOverlay.Management(profileRevision: 3, revision: 4)
    overlay.management[p2] = TimelineCacheOverlay.Management(profileRevision: nil, revision: 5)

    // .userName with own ProfileHeaderEntry invalidates only when pageRevision < profileRevision.
    let ownHeaderQuery = QueryIdentity(account: account, timeline: .userName, owner: "my_handle")
    let ownHeaderArchive = makeArchive(
      query: ownHeaderQuery,
      entries: [
        TimelineEntry(
          id: EntryIdentity(query: ownHeaderQuery, entryID: ProfileHeaderEntry.entryID),
          sortIndex: "1", content: .item(.user(actor)))
      ],
      posts: [],
      users: [makeUser(id: actor, name: "Me", fetchedAt: baseTime)],
      fetchedAt: baseTime)
    #expect(try overlay.apply(ownHeaderArchive, pageRevision: 2)?.fetchedAt == nil)
    #expect(try overlay.apply(ownHeaderArchive, pageRevision: 3)?.fetchedAt == baseTime)

    // .userName with another user's ProfileHeaderEntry does not invalidate.
    let otherUser = UserIdentity(userID: "someone-else")
    let otherHeaderArchive = makeArchive(
      query: ownHeaderQuery,
      entries: [
        TimelineEntry(
          id: EntryIdentity(query: ownHeaderQuery, entryID: ProfileHeaderEntry.entryID),
          sortIndex: "1", content: .item(.user(otherUser)))
      ],
      posts: [],
      users: [makeUser(id: otherUser, name: "Other", fetchedAt: baseTime)],
      fetchedAt: baseTime)
    #expect(try overlay.apply(otherHeaderArchive, pageRevision: 2)?.fetchedAt == baseTime)

    // .hiddenReplies invalidates when post is in postIDs and pageRevision < change.revision.
    let hiddenQuery = QueryIdentity(account: account, timeline: .hiddenReplies, owner: "root-post")
    let hiddenArchive = makeArchive(
      query: hiddenQuery,
      entries: [
        TimelineEntry(
          id: EntryIdentity(query: hiddenQuery, entryID: "e-p2"), sortIndex: "1",
          content: .item(.post(.present(p2), repost: nil)))
      ],
      posts: [makeProjection(id: p2, author: otherUser)],
      users: [makeUser(id: otherUser, name: "Other", fetchedAt: baseTime)],
      fetchedAt: baseTime)
    #expect(try overlay.apply(hiddenArchive, pageRevision: 4)?.fetchedAt == nil)
    #expect(try overlay.apply(hiddenArchive, pageRevision: 5)?.fetchedAt == baseTime)
  }

  @Test func largeBatchOverlayApplyOf300PostsAnd300AuthorsMatchesExactSemantics() throws {
    let query = QueryIdentity(account: account, timeline: .home)
    let count = 300
    var entries: [TimelineEntry] = []
    var posts: [PostProjection] = []
    var users: [UserRecord] = []
    var initialRelationships: [UserRelationship] = []
    var overlay = TimelineCacheOverlay(account: account)
    overlay.revision = 10

    var expectedRetired: Set<PostIdentity> = [PostIdentity(postID: "pre-retired-bulk")]
    overlay.removedReposts = [PostIdentity(postID: "pre-retired-bulk")]

    for index in 0..<count {
      let tag = padded(index)
      let author = UserIdentity(userID: "author-\(tag)")
      let postID = PostIdentity(postID: "post-\(tag)")
      let outerID = PostIdentity(postID: "outer-\(tag)")
      let extraOuterID = PostIdentity(postID: "extra-outer-\(tag)")
      users.append(makeUser(id: author, name: "Author \(tag)", fetchedAt: baseTime))

      let entry: TimelineEntry
      if index % 3 == 0 {
        entry = TimelineEntry(
          id: EntryIdentity(query: query, entryID: "row-\(tag)"), sortIndex: "\(count - index)",
          content: .item(
            .post(
              .present(postID),
              repost: RepostContext(outerPost: outerID, actor: actor, original: .present(postID)))))
        expectedRetired.insert(outerID)
      } else if index % 3 == 1 {
        entry = TimelineEntry(
          id: EntryIdentity(query: query, entryID: "row-\(tag)"), sortIndex: "\(count - index)",
          content: .module([
            TimelineModuleItem(
              id: "mod-\(tag)",
              content: .post(
                .present(postID),
                repost: RepostContext(
                  outerPost: outerID, actor: actor,
                  original: .tombstone(postID, text: "tomb-\(tag)")))),
            TimelineModuleItem(
              id: "mod-other-\(tag)",
              content: .post(
                .present(postID),
                repost: RepostContext(
                  outerPost: PostIdentity(postID: "other-actor-\(tag)"), actor: author,
                  original: .present(postID)))),
          ]))
        expectedRetired.insert(outerID)
      } else {
        entry = TimelineEntry(
          id: EntryIdentity(query: query, entryID: "row-\(tag)"), sortIndex: "\(count - index)",
          content: .item(.post(.present(postID), repost: nil)))
      }
      entries.append(entry)

      let savedVersion = PostProjectionVersion(store: storeA, revision: 5)
      posts.append(
        makeProjection(
          id: postID, author: author, counts: [.likes: index, .reposts: 10 + index],
          fields: [.liked: false, .reposted: true], version: savedVersion))

      let removalVersion: PostProjectionVersion?
      if index % 4 == 0 {
        removalVersion = PostProjectionVersion(store: storeA, revision: 4)  // Older same-store.
      } else if index % 4 == 1 {
        removalVersion = PostProjectionVersion(store: storeA, revision: 6)  // Newer same-store.
      } else if index % 4 == 2 {
        removalVersion = PostProjectionVersion(store: storeB, revision: 1)  // Different store.
      } else {
        removalVersion = nil
      }
      overlay.removals[postID] = TimelineCacheOverlay.Removal(
        original: postID, outerPosts: [extraOuterID], repostCount: index % 5 == 0 ? nil : index,
        version: removalVersion)
      expectedRetired.insert(extraOuterID)

      if index % 2 == 0 {
        initialRelationships.append(
          makeRelationship(
            user: author, fields: [.following: true],
            fetchedAt: baseTime.addingTimeInterval(10), revision: 1))
      }
      let incomingFetchedAt: Date? =
        if index % 4 == 0 {
          baseTime.addingTimeInterval(5)  // Stale for even indices (initial is +10).
        } else if index % 4 == 1 {
          nil
        } else {
          baseTime.addingTimeInterval(20)
        }
      overlay.relationships[author] = makeRelationship(
        user: author, fields: [.muted: index % 3 == 0], fetchedAt: incomingFetchedAt, revision: 2)
    }

    let archive = makeArchive(
      query: query, entries: entries, posts: posts, users: users,
      relationships: initialRelationships,
      viewport: ViewportAnchor(entryID: "row-042", offset: 15),
      fetchedAt: baseTime)

    let applied = try #require(try overlay.apply(archive, pageRevision: 0))
    try applied.validate()
    #expect(applied.viewport == archive.viewport)
    #expect(applied.cursors == archive.cursors)
    #expect(applied.fetchedAt == archive.fetchedAt)
    #expect(applied.removedReposts == expectedRetired)
    #expect(applied.posts.count == count)
    for index in 0..<count {
      let tag = padded(index)
      let post = applied.posts[index]
      #expect(post.post.id == PostIdentity(postID: "post-\(tag)"))
      if index % 4 == 0 {
        #expect(post.viewer.fields[.reposted] == true)
        #expect(post.post.counts[.reposts] == 10 + index)
        #expect(post.version == PostProjectionVersion(store: storeA, revision: 5))
      } else {
        #expect(post.viewer.fields[.reposted] == false)
        #expect(post.post.counts[.reposts] == (index % 5 == 0 ? nil : index))
        let expectedVersion: PostProjectionVersion? =
          switch index % 4 {
          case 1: PostProjectionVersion(store: storeA, revision: 6)
          case 2: PostProjectionVersion(store: storeB, revision: 1)
          default: PostProjectionVersion(store: storeA, revision: 5)
          }
        #expect(post.version == expectedVersion)
      }
    }
    let appliedRelationships = try #require(applied.relationships)
    #expect(appliedRelationships.count == count)
    for index in 0..<count {
      let tag = padded(index)
      let rel = appliedRelationships[index]
      #expect(rel.user == UserIdentity(userID: "author-\(tag)"))
      if index % 4 == 0 {
        // Even index had initial fetchedAt +10; incoming +5 is stale -> untouched.
        #expect(rel.fields == [.following: true])
        #expect(rel.fetchedAt == baseTime.addingTimeInterval(10))
        #expect(rel.revision == 1)
      } else if index % 2 == 0 {
        // Even index with incoming +20 merges with initial .following: true.
        #expect(rel.fields == [.following: true, .muted: index % 3 == 0])
        #expect(rel.fetchedAt == baseTime.addingTimeInterval(20))
        #expect(rel.revision == 2)
      } else {
        // Odd index had no initial relationship -> inserted directly.
        #expect(rel.fields == [.muted: index % 3 == 0])
        #expect(rel.fetchedAt == (index % 4 == 1 ? nil : baseTime.addingTimeInterval(20)))
        #expect(rel.revision == 2)
      }
    }

    // Also verify exact full equality against the sequential reference on a 40-item slice.
    let sliceCount = 40
    let sliceEntries = Array(entries.prefix(sliceCount))
    let slicePosts = Array(posts.prefix(sliceCount))
    let sliceUsers = Array(users.prefix(sliceCount))
    let sliceInitialRels = initialRelationships.filter {
      $0.user.userID < "author-\(padded(sliceCount))"
    }
    let sliceArchive = makeArchive(
      query: query, entries: sliceEntries, posts: slicePosts, users: sliceUsers,
      relationships: sliceInitialRels,
      viewport: ViewportAnchor(entryID: "row-010", offset: 4),
      fetchedAt: baseTime)
    let sliceActual = try #require(try overlay.apply(sliceArchive, pageRevision: 0))
    let sliceExpected = try #require(try referenceApply(overlay, to: sliceArchive, pageRevision: 0))
    #expect(sliceActual == sliceExpected)
  }
}
