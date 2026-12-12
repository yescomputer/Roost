import Foundation
import RoostIdentity
import RoostText
import Testing

@testable import RoostDomain
@testable import RoostPersistence

@Suite("TimelineCacheOverlay compact storage")
struct TimelineCacheOverlayCompactStorageTests {
  private let account = AccountID(userID: "compact-owner")
  private let storeA = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
  private let storeB = UUID(uuidString: "22222222-2222-4222-8222-222222222222")!

  private func makeCompactProjection(
    postID: String,
    account: AccountID? = nil,
    counts: [PostCount: Int] = [.likes: 11, .reposts: 4, .bookmarks: 2],
    fields: [PostViewerField: Bool] = [.liked: true, .reposted: false, .bookmarked: true],
    viewerRevision: UInt64 = 4,
    version: PostProjectionVersion? = nil
  ) -> PostProjection {
    var post = PostRecord(id: PostIdentity(postID: postID))
    post.counts = counts
    var viewer = ViewerState(account: account ?? self.account)
    viewer.revision = viewerRevision
    viewer.fields = fields
    return PostProjection(post: post, viewer: viewer, version: version)
  }

  private func makeArchive(
    posts: [PostProjection],
    fetchedAt: Date? = nil
  ) -> TimelineArchive {
    let query = QueryIdentity(account: account, timeline: .home)
    var state = TimelineState(query: query)
    state.entries = posts.enumerated().map { index, projection in
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "row-\(index)"),
        sortIndex: "\(posts.count - index)",
        content: .item(.post(.present(projection.post.id), repost: nil)))
    }
    state.fetchedAt = fetchedAt
    let binding = TimelineBinding(
      slotID: UUID(uuidString: "33333333-3333-4333-8333-333333333333")!,
      identity: UUID(uuidString: "44444444-4444-4444-8444-444444444444")!,
      query: query,
      account: AccountRef(id: account, sessionGeneration: 1))
    return TimelineArchive(
      snapshot: TimelineSnapshot(
        binding: binding,
        state: state,
        posts: Dictionary(uniqueKeysWithValues: posts.map { ($0.post.id, $0) }),
        users: [:]))
  }

  @Test func compactStorageFootprintIsDramaticallySmallerThanPostProjection() {
    #expect(MemoryLayout<CompactPostProjection>.stride <= 128)
    #expect(MemoryLayout<TimelineCacheOverlay.Interaction>.stride <= 128)
    #expect(
      MemoryLayout<TimelineCacheOverlay.Interaction>.stride * 8
        <= MemoryLayout<PostProjection>.stride)
  }

  @Test func compactAndLegacyPostProjectionJsonAreBidirectionallyInteroperable() throws {
    let cases: [PostProjection] = [
      makeCompactProjection(
        postID: "all-fields",
        counts: [.likes: 0, .reposts: 12, .bookmarks: 3],
        fields: [.liked: false, .reposted: true, .bookmarked: false],
        viewerRevision: 9,
        version: PostProjectionVersion(store: storeA, revision: 9)),
      makeCompactProjection(
        postID: "partial-fields",
        counts: [.likes: 7],
        fields: [.bookmarked: true],
        viewerRevision: 1,
        version: nil),
      makeCompactProjection(
        postID: "empty-maps",
        counts: [:],
        fields: [:],
        viewerRevision: 0,
        version: nil),
    ]

    let encoder = JSONEncoder()
    let decoder = JSONDecoder()

    var overlay = TimelineCacheOverlay(account: account)
    overlay.revision = 3

    for expected in cases {
      let compact = CompactPostProjection(expected)
      #expect(compact.isCompact)
      #expect(compact.projection == expected)

      // Legacy PostProjection JSON -> CompactPostProjection fast path.
      let legacyData = try encoder.encode(expected)
      let decodedFromLegacy = try decoder.decode(CompactPostProjection.self, from: legacyData)
      #expect(decodedFromLegacy.isCompact)
      #expect(decodedFromLegacy.projection == expected)

      // CompactPostProjection JSON -> legacy PostProjection.
      let compactData = try encoder.encode(compact)
      let decodedAsLegacy = try decoder.decode(PostProjection.self, from: compactData)
      #expect(decodedAsLegacy == expected)

      overlay.interactions[expected.post.id] = TimelineCacheOverlay.Interaction(
        action: .like, projection: expected)
    }

    try overlay.validate()
    let encodedOverlay = try encoder.encode(overlay)
    let root = try #require(JSONSerialization.jsonObject(with: encodedOverlay) as? [String: Any])
    #expect(root["formatVersion"] as? Int == TimelineCacheOverlay.currentFormat)
    #expect(root["observedPosts"] == nil)

    let restored = try decoder.decode(TimelineCacheOverlay.self, from: encodedOverlay)
    try restored.validate()
    #expect(restored.interactions.count == cases.count)
    for expected in cases {
      let interaction = try #require(restored.interactions[expected.post.id])
      #expect(interaction.action == .like)
      #expect(interaction.projection == expected)
    }
  }

  @Test func nonStandardProjectionsPreserveExtraFieldsAndValidationRejectsBodies() throws {
    let encoder = JSONEncoder()
    let decoder = JSONDecoder()

    // 1. Forbidden body fields (.content, .media, .card) must stay lossless and fail validate().
    var withContent = makeCompactProjection(postID: "p-content")
    var contentPost = withContent.post
    contentPost.content = .plain(
      TextDocument(rawText: "private body", textRevision: "rev-1", indexUnit: .unicodeScalar))
    withContent = PostProjection(
      post: contentPost, viewer: withContent.viewer, version: withContent.version)

    var withMedia = makeCompactProjection(postID: "p-media")
    var mediaPost = withMedia.post
    mediaPost.media = [
      Media(
        id: .remote("m-1"), kind: .image, previewURL: nil, alt: "alt", width: 100, height: 100,
        durationMilliseconds: nil, variants: [])
    ]
    withMedia = PostProjection(
      post: mediaPost, viewer: withMedia.viewer, version: withMedia.version)

    var withCard = makeCompactProjection(postID: "p-card")
    var cardPost = withCard.post
    cardPost.card = PostCard(
      kind: .summary, url: try #require(URL(string: "https://example.com")), title: "Card")
    withCard = PostProjection(
      post: cardPost, viewer: withCard.viewer, version: withCard.version)

    for forbidden in [withContent, withMedia, withCard] {
      let compact = CompactPostProjection(forbidden)
      #expect(!compact.isCompact)
      #expect(compact.projection == forbidden)

      var overlay = TimelineCacheOverlay(account: account)
      overlay.interactions[forbidden.post.id] = TimelineCacheOverlay.Interaction(
        action: .like, projection: forbidden)
      #expect(throws: TimelineCacheError.wrongOwner) {
        try overlay.validate()
      }

      // Persisted JSON carrying leaked body must also decode losslessly and fail validate().
      let encoded = try encoder.encode(overlay)
      let decoded = try decoder.decode(TimelineCacheOverlay.self, from: encoded)
      #expect(decoded.interactions[forbidden.post.id]?.projection == forbidden)
      #expect(throws: TimelineCacheError.wrongOwner) {
        try decoded.validate()
      }
    }

    // 2. Non-forbidden extra fields must remain lossless and still pass validate().
    var extraPost = PostRecord(id: PostIdentity(postID: "p-extra"))
    extraPost.contentRevision = 7
    extraPost.author = UserIdentity(userID: "author-1")
    extraPost.counts = [.likes: 3, .replies: 5]
    var extraViewer = ViewerState(account: account)
    extraViewer.revision = 2
    extraViewer.fields = [.liked: true]
    extraViewer.visibility = .limited("notice")
    extraViewer.conversationMuted = true
    var withExtras = PostProjection(
      post: extraPost, viewer: extraViewer,
      version: PostProjectionVersion(store: storeA, revision: 2))
    withExtras.conversationMuteReadVersion = PostProjectionVersion(store: storeB, revision: 3)

    let wrappedExtras = CompactPostProjection(withExtras)
    #expect(!wrappedExtras.isCompact)
    #expect(wrappedExtras.projection == withExtras)

    var extraOverlay = TimelineCacheOverlay(account: account)
    extraOverlay.interactions[extraPost.id] = TimelineCacheOverlay.Interaction(
      action: .like, projection: withExtras)
    try extraOverlay.validate()
    let roundTrippedExtras = try decoder.decode(
      TimelineCacheOverlay.self, from: try encoder.encode(extraOverlay))
    try roundTrippedExtras.validate()
    #expect(roundTrippedExtras.interactions[extraPost.id]?.projection == withExtras)

    // 3. Explicit JSON null for an optional field decodes cleanly and compacts.
    let explicitNullJSON = Data(
      """
      {
        "post": {
          "id": {"provider": "x", "postID": "p-null"},
          "contentRevision": 0,
          "counts": ["likes", 5],
          "content": null
        },
        "viewer": {
          "account": {"provider": "x", "userID": "compact-owner"},
          "revision": 1,
          "fields": ["liked", true]
        }
      }
      """.utf8)
    let decodedNull = try decoder.decode(CompactPostProjection.self, from: explicitNullJSON)
    #expect(decodedNull.isCompact)
    #expect(decodedNull.projection.post.counts == [.likes: 5])
    #expect(decodedNull.projection.viewer.fields == [.liked: true])

    // 4. Malformed payloads must still throw decoding errors.
    let malformedPayloads = [
      """
      {"post":{"id":{"provider":"x","postID":"p1"},"contentRevision":0,"counts":["likes"]},"viewer":{"account":{"provider":"x","userID":"compact-owner"},"revision":0,"fields":[]}}
      """,
      """
      {"post":{"id":{"provider":"x","postID":"p1"},"contentRevision":0,"counts":["likes","bad"]},"viewer":{"account":{"provider":"x","userID":"compact-owner"},"revision":0,"fields":[]}}
      """,
      """
      {"post":{"id":{"provider":"x","postID":"p1"},"contentRevision":0,"counts":[],"content":123},"viewer":{"account":{"provider":"x","userID":"compact-owner"},"revision":0,"fields":[]}}
      """,
      """
      {"post":{"id":{"provider":"x","postID":"p1"},"counts":[]},"viewer":{"account":{"provider":"x","userID":"compact-owner"},"revision":0,"fields":[]}}
      """,
    ]
    for raw in malformedPayloads {
      #expect(throws: (any Error).self) {
        _ = try decoder.decode(CompactPostProjection.self, from: Data(raw.utf8))
      }
    }

    // 5. Cross-account, empty postID, and key/value postID mismatch fail validate().
    var foreignOverlay = TimelineCacheOverlay(account: account)
    foreignOverlay.interactions[PostIdentity(postID: "p-foreign")] =
      TimelineCacheOverlay.Interaction(
        action: .like,
        projection: makeCompactProjection(
          postID: "p-foreign", account: AccountID(userID: "other-owner")))
    #expect(throws: TimelineCacheError.wrongOwner) {
      try foreignOverlay.validate()
    }

    var emptyIDOverlay = TimelineCacheOverlay(account: account)
    emptyIDOverlay.interactions[PostIdentity(postID: "")] = TimelineCacheOverlay.Interaction(
      action: .like, projection: makeCompactProjection(postID: ""))
    #expect(throws: TimelineCacheError.wrongOwner) {
      try emptyIDOverlay.validate()
    }

    var mismatchOverlay = TimelineCacheOverlay(account: account)
    mismatchOverlay.interactions[PostIdentity(postID: "p-key")] = TimelineCacheOverlay.Interaction(
      action: .like, projection: makeCompactProjection(postID: "p-other"))
    #expect(throws: TimelineCacheError.wrongOwner) {
      try mismatchOverlay.validate()
    }
  }

  @Test func observedVersionOrderingCarryOverAndLruEvictionRemainIntact() throws {
    let p1 = PostIdentity(postID: "p-1")
    let ownerActor = UserIdentity(provider: account.provider, userID: account.userID)
    let repostID = PostIdentity(postID: "p-own-repost")

    var overlay = TimelineCacheOverlay(account: account)
    overlay.removals[p1] = TimelineCacheOverlay.Removal(
      original: p1, outerPosts: [], repostCount: 0,
      version: PostProjectionVersion(store: storeA, revision: 4))

    // Confirm at rev 5, then observe stale rev 3 (ignored) and newer rev 6 (updates interaction & clears removal).
    overlay.confirm(
      ConfirmedPostInteraction(
        action: .like,
        projection: makeCompactProjection(
          postID: p1.postID, counts: [.likes: 10], fields: [.liked: true],
          viewerRevision: 5, version: PostProjectionVersion(store: storeA, revision: 5))))

    let staleArchive = makeArchive(posts: [
      makeCompactProjection(
        postID: p1.postID, counts: [.likes: 1], fields: [.liked: false],
        viewerRevision: 3, version: PostProjectionVersion(store: storeA, revision: 3))
    ])
    let changedByStale = overlay.observe(staleArchive)
    #expect(!changedByStale)
    #expect(overlay.interactions[p1]?.projection.post.counts[.likes] == 10)
    #expect(overlay.removals[p1] != nil)

    var ownRepost = PostRecord(id: repostID)
    ownRepost.author = ownerActor
    ownRepost.repost = .present(p1)
    let newerArchive = makeArchive(posts: [
      makeCompactProjection(
        postID: p1.postID, counts: [.likes: 12], fields: [.liked: true],
        viewerRevision: 6, version: PostProjectionVersion(store: storeA, revision: 6)),
      PostProjection(post: ownRepost, viewer: ViewerState(account: account)),
    ])
    let changedByNew = overlay.observe(newerArchive)
    #expect(changedByNew)
    #expect(overlay.interactions[p1]?.projection.post.counts[.likes] == 12)
    #expect(overlay.removals[p1] == nil)
    #expect(overlay.ownReposts[p1] == [repostID])

    // Older same-store confirm must keep newer observed projection; different store wins.
    overlay.confirm(
      ConfirmedPostInteraction(
        action: .bookmark,
        projection: makeCompactProjection(
          postID: p1.postID, counts: [.likes: 2, .bookmarks: 1],
          fields: [.liked: false, .bookmarked: true], viewerRevision: 4,
          version: PostProjectionVersion(store: storeA, revision: 4))))
    #expect(overlay.interactions[p1]?.action == .bookmark)
    #expect(overlay.interactions[p1]?.projection.post.counts[.likes] == 12)
    #expect(
      overlay.interactions[p1]?.projection.version
        == PostProjectionVersion(store: storeA, revision: 6))

    overlay.confirm(
      ConfirmedPostInteraction(
        action: .like,
        projection: makeCompactProjection(
          postID: p1.postID, counts: [.likes: 99], fields: [.liked: true],
          viewerRevision: 1, version: PostProjectionVersion(store: storeB, revision: 1))))
    #expect(overlay.interactions[p1]?.projection.post.counts[.likes] == 99)
    #expect(
      overlay.interactions[p1]?.projection.version
        == PostProjectionVersion(store: storeB, revision: 1))

    // carryObservations transfers to empty same-account overlay only.
    var reloaded = TimelineCacheOverlay(account: account)
    reloaded.carryObservations(from: overlay)
    #expect(reloaded.observedPosts[p1]?.projection.post.counts[.likes] == 99)

    var foreign = TimelineCacheOverlay(account: AccountID(userID: "other"))
    foreign.carryObservations(from: overlay)
    #expect(foreign.observedPosts.isEmpty)

    // observedClock refreshes touched entries so LRU eviction drops untouched oldest first.
    var bounded = TimelineCacheOverlay(account: account)
    let limit = TimelineCacheOverlay.maximumObservedPosts
    for index in 0..<limit {
      bounded.confirm(
        ConfirmedPostInteraction(
          action: .like,
          projection: makeCompactProjection(postID: "lru-\(index)", counts: [.likes: index])))
    }
    // Refresh lru-0 so it becomes newer than lru-1, then insert one more to trigger eviction.
    bounded.confirm(
      ConfirmedPostInteraction(
        action: .like,
        projection: makeCompactProjection(postID: "lru-0", counts: [.likes: 10_000])))
    bounded.confirm(
      ConfirmedPostInteraction(
        action: .like,
        projection: makeCompactProjection(postID: "lru-\(limit)", counts: [.likes: limit])))

    let observed = bounded.observedPosts
    #expect(observed.count == limit * 3 / 4)
    #expect(observed[PostIdentity(postID: "lru-0")]?.projection.post.counts[.likes] == 10_000)
    #expect(observed[PostIdentity(postID: "lru-\(limit)")] != nil)
    #expect(observed[PostIdentity(postID: "lru-1")] == nil)
    try bounded.validate()
  }
}
