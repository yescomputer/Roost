import Foundation
import RoostIdentity
import RoostText
import Testing

@testable import RoostDomain
@testable import RoostProtocol

struct EntityStoreTests {
  @Test func profileDetailsRespectFieldOrderClearingAndAccountIsolation() throws {
    var store = EntityStore()
    var patch = UserPatch(id: userID, fetchedAt: Date())
    patch.bannerURL = .value(URL(string: "https://example.invalid/banner.png")!)
    patch.location = .value("上海")
    patch.website = .value(URL(string: "https://example.invalid/")!)
    patch.joinedAt = .value(Date(timeIntervalSince1970: 100))
    patch.protected = .value(true)
    var delta = EntityDelta()
    delta.users = [patch]
    try store.apply(delta, account: a, order: 1)
    let first = try #require(store.users(account: a)[userID])
    #expect(store.users(account: b).isEmpty)
    delta.users = [UserPatch(id: userID, fetchedAt: Date())]
    try store.apply(delta, account: a, order: 2)
    #expect(store.users(account: a)[userID] == first)
    let roundTrip = try JSONDecoder().decode(UserRecord.self, from: JSONEncoder().encode(first))
    #expect(roundTrip == first)
    var old = try #require(
      JSONSerialization.jsonObject(with: JSONEncoder().encode(first)) as? [String: Any])
    for key in ["bannerURL", "location", "website", "joinedAt", "protected", "knownProfileDetails"]
    {
      old.removeValue(forKey: key)
    }
    let prior = try JSONDecoder().decode(
      UserRecord.self, from: JSONSerialization.data(withJSONObject: old))
    #expect(prior.bannerURL == nil && prior.location == nil && prior.protected == nil)
    var cleared = UserPatch(id: userID, fetchedAt: Date())
    cleared.bannerURL = .null
    cleared.location = .null
    cleared.website = .null
    cleared.joinedAt = .null
    cleared.protected = .null
    delta.users = [cleared]
    try store.apply(delta, account: a, order: 3)
    delta.users = [patch]
    try store.apply(delta, account: a, order: 1)
    let final = try #require(store.users(account: a)[userID])
    #expect(final.bannerURL == nil && final.location == nil && final.website == nil)
    #expect(final.joinedAt == nil && final.protected == nil)
    #expect(
      final.knownProfileDetails == ["banner", "location", "website", "joinedAt", "protected"])
    let query = QueryIdentity(account: a, timeline: .user, owner: userID.userID)
    let owner = AccountRef(id: a, sessionGeneration: 1)
    let binding = TimelineBinding(slotID: UUID(), identity: UUID(), query: query, account: owner)
    var state = TimelineState(query: query)
    state.entries = [
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "profile"), sortIndex: "1",
        content: .item(.user(userID)))
    ]
    let archive = TimelineArchive(
      snapshot: TimelineSnapshot(binding: binding, state: state, posts: [:], users: [userID: final])
    )
    let saved = try JSONDecoder().decode(TimelineArchive.self, from: JSONEncoder().encode(archive))
    var reopened = EntityStore()
    try reopened.apply(saved.entityDelta, account: a, order: 0)
    try reopened.apply(delta, account: a, order: 0)
    #expect(reopened.users(account: a)[userID]?.bannerURL == nil)
    #expect(reopened.users(account: a)[userID]?.website == nil)
  }
  private let a = AccountID(userID: "fixture-a")
  private let b = AccountID(userID: "fixture-b")
  private let postID = PostIdentity(postID: "original")
  private let userID = UserIdentity(userID: "author")
  private func content(_ text: String, revision: String = "response-1") -> PostContent {
    .plain(TextDocument(rawText: text, textRevision: revision, indexUnit: .unicodeScalar))
  }

  @Test func cardsRespectFieldOrderExplicitRemovalAndAccountPartitions() throws {
    var store = EntityStore()
    let card = PostCard(
      kind: .summary, url: try #require(URL(string: "https://example.invalid/page")), title: "Title"
    )
    var patch = PostPatch(id: postID)
    patch.card = .value(card)
    var delta = EntityDelta()
    delta.posts = [patch]
    try store.apply(delta, account: a, order: 0)
    #expect(store.post(account: a, id: postID)?.card == card)
    #expect(store.post(account: b, id: postID) == nil)
    let firstRevision = try #require(store.post(account: a, id: postID)?.contentRevision)
    patch.card = .missing
    delta.posts = [patch]
    try store.apply(delta, account: a, order: 1)
    #expect(store.post(account: a, id: postID)?.card == card)
    patch.card = .null
    delta.posts = [patch]
    try store.apply(delta, account: a, order: 2)
    #expect(store.post(account: a, id: postID)?.card == nil)
    #expect(try #require(store.post(account: a, id: postID)?.contentRevision) > firstRevision)
    patch.card = .value(card)
    delta.posts = [patch]
    try store.apply(delta, account: a, order: 0)
    try store.apply(delta, account: a, order: 1)
    #expect(store.post(account: a, id: postID)?.card == nil)
    try store.apply(delta, account: a, order: 3)
    #expect(store.post(account: a, id: postID)?.card == card)
  }

  @Test(arguments: [2, 3, 4])
  func pollAndLinkReplaceAtomicallyWithoutStaleCacheOrCrossAccountLeakage(choiceCount: Int) throws {
    var store = EntityStore()
    let poll = PostCard(
      kind: .poll, url: try #require(URL(string: "https://example.invalid/poll")),
      poll: PostPoll(
        id: "card://synthetic",
        choices: (1...choiceCount).map { .init(id: "choice\($0)", label: "Option \($0)") },
        countsAreFinal: false))
    let link = PostCard(
      kind: .summary, url: try #require(URL(string: "https://example.invalid/page")), title: "Link")
    func delta(_ card: FieldInput<PostCard>) -> EntityDelta {
      var patch = PostPatch(id: postID)
      patch.card = card
      var delta = EntityDelta()
      delta.posts = [patch]
      return delta
    }
    try store.apply(delta(.value(poll)), account: a, order: 2)
    try store.apply(delta(.value(link)), account: b, order: 3)
    #expect(store.post(account: a, id: postID)?.card == poll)
    #expect(store.post(account: b, id: postID)?.card == link)
    try store.apply(delta(.value(link)), account: a, order: 4)
    try store.apply(delta(.value(poll)), account: a, order: 0)
    try store.apply(delta(.value(poll)), account: a, order: 3)
    #expect(store.post(account: a, id: postID)?.card == link)
    try store.apply(delta(.value(poll)), account: a, order: 5)
    try store.apply(delta(.missing), account: a, order: 6)
    #expect(store.post(account: a, id: postID)?.card == poll)
    try store.apply(delta(.null), account: a, order: 7)
    try store.apply(delta(.value(poll)), account: a, order: 0)
    #expect(store.post(account: a, id: postID)?.card == nil)
  }

  @Test func archivesWrittenBeforeCardsRemainReadable() throws {
    var record = PostRecord(id: postID)
    record.content = content("Original body")
    record.card = PostCard(
      kind: .summary, url: try #require(URL(string: "https://example.invalid/page")))
    let encoded = try JSONEncoder().encode(record)
    var old = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    old.removeValue(forKey: "card")
    let decoded = try JSONDecoder().decode(
      PostRecord.self, from: JSONSerialization.data(withJSONObject: old))
    #expect(decoded.card == nil && decoded.content == record.content && decoded.id == record.id)
  }

  @Test(arguments: [UInt64(0), 1])
  func staleTextCannotFillTranslationFields(order: UInt64) throws {
    var store = EntityStore()
    var fresh = PostPatch(id: postID)
    fresh.content = .value(content("edited text"))
    var delta = EntityDelta()
    delta.posts = [fresh]
    try store.apply(delta, account: a, order: 10)
    var stale = PostPatch(id: postID)
    stale.content = .value(content("original text"))
    stale.translation = .value(
      PostTranslation(text: "原文", sourceLanguage: "en", destinationLanguage: "zh"))
    stale.translatable = .value(false)
    delta.posts = [stale]
    try store.apply(delta, account: a, order: order)
    #expect(store.post(account: a, id: postID)?.content == content("edited text"))
    #expect(store.post(account: a, id: postID)?.translation == nil)
    #expect(store.post(account: a, id: postID)?.translatable == nil)
  }

  @Test func changedSourceRejectsLatePartialTranslationAndEligibility() throws {
    var store = EntityStore()
    var patch = PostPatch(id: postID)
    patch.content = .value(content("original text"))
    patch.translation = .value(
      PostTranslation(text: "原文", sourceLanguage: "en", destinationLanguage: "zh"))
    patch.translatable = .value(false)
    var delta = EntityDelta()
    delta.posts = [patch]
    try store.apply(delta, account: a, order: 1)
    var edited = PostPatch(id: postID)
    edited.content = .value(content("edited text"))
    delta.posts = [edited]
    try store.apply(delta, account: a, order: 2)
    #expect(store.post(account: a, id: postID)?.translation == nil)
    #expect(store.post(account: a, id: postID)?.translatable == nil)
    patch.content = .missing
    delta.posts = [patch]
    try store.apply(delta, account: a, order: 1)
    #expect(store.post(account: a, id: postID)?.translation == nil)
    #expect(store.post(account: a, id: postID)?.translatable == nil)
    // A current partial update can still supply fields for the current source.
    try store.apply(delta, account: a, order: 3)
    #expect(store.post(account: a, id: postID)?.translation != nil)
    #expect(store.post(account: a, id: postID)?.translatable == false)
  }

  @Test(arguments: [false, true])
  func clearingSourceAlsoClearsTranslation(contradictoryTranslation: Bool) throws {
    var store = EntityStore()
    var patch = PostPatch(id: postID)
    patch.content = .value(content("original text"))
    patch.translation = .value(
      PostTranslation(text: "原文", sourceLanguage: "en", destinationLanguage: "zh"))
    patch.translatable = .value(true)
    var delta = EntityDelta()
    delta.posts = [patch]
    try store.apply(delta, account: a, order: 1)
    patch.content = .null
    if !contradictoryTranslation {
      patch.translation = .missing
      patch.translatable = .missing
    }
    delta.posts = [patch]
    try store.apply(delta, account: a, order: 2)
    #expect(store.post(account: a, id: postID)?.content == nil)
    #expect(store.post(account: a, id: postID)?.translation == nil)
    #expect(store.post(account: a, id: postID)?.translatable == nil)
  }

  @Test func matchingCachedSourceCanFillUnknownTranslationWithoutReplacingNewTextRevision() throws {
    var store = EntityStore()
    var fresh = PostPatch(id: postID)
    fresh.content = .value(content("same text", revision: "fresh"))
    var delta = EntityDelta()
    delta.posts = [fresh]
    try store.apply(delta, account: a, order: 10)
    var cached = PostPatch(id: postID)
    cached.content = .value(content("same text", revision: "cached"))
    let translation = PostTranslation(
      text: "相同正文", sourceLanguage: "en", destinationLanguage: "zh")
    cached.translation = .value(translation)
    cached.translatable = .value(false)
    delta.posts = [cached]
    try store.apply(delta, account: a, order: 0)
    #expect(store.post(account: a, id: postID)?.content == content("same text", revision: "fresh"))
    #expect(store.post(account: a, id: postID)?.translation == translation)
    #expect(store.post(account: a, id: postID)?.translatable == false)
    // Explicit live absence remains authoritative over this cache.
    fresh.translation = .null
    fresh.translatable = .value(true)
    delta.posts = [fresh]
    try store.apply(delta, account: a, order: 11)
    delta.posts = [cached]
    try store.apply(delta, account: a, order: 0)
    #expect(store.post(account: a, id: postID)?.translation == nil)
    #expect(store.post(account: a, id: postID)?.translatable == true)
  }

  @Test func cacheWithoutSourceCannotAttachTranslationToCurrentText() throws {
    var store = EntityStore()
    var patch = PostPatch(id: postID)
    patch.content = .value(content("current text"))
    var delta = EntityDelta()
    delta.posts = [patch]
    try store.apply(delta, account: a, order: 1)
    patch.content = .missing
    patch.translation = .value(
      PostTranslation(text: "未知来源", sourceLanguage: "en", destinationLanguage: "zh"))
    patch.translatable = .value(false)
    delta.posts = [patch]
    try store.apply(delta, account: a, order: 0)
    #expect(store.post(account: a, id: postID)?.translation == nil)
    #expect(store.post(account: a, id: postID)?.translatable == nil)
  }

  @Test func latePartialTranslationCannotFillUnknownFieldsForANewerSource() throws {
    var store = EntityStore()
    var patch = PostPatch(id: postID)
    patch.content = .value(content("current text"))
    var delta = EntityDelta()
    delta.posts = [patch]
    try store.apply(delta, account: a, order: 10)
    patch.content = .missing
    patch.translation = .value(
      PostTranslation(text: "先前正文", sourceLanguage: "en", destinationLanguage: "zh"))
    patch.translatable = .value(false)
    delta.posts = [patch]
    try store.apply(delta, account: a, order: 1)
    #expect(store.post(account: a, id: postID)?.translation == nil)
    #expect(store.post(account: a, id: postID)?.translatable == nil)
  }

  /// X's translation belongs to the text it was made from (MODEL-07): the same text from a later
  /// response keeps it, changed text without a translation of its own drops it, and X saying
  /// none is available removes it.
  @Test func test_MODEL_07_aTranslationLastsOnlyAsLongAsItsText() throws {
    var store = EntityStore()
    let translation = PostTranslation(
      text: "Released today", sourceLanguage: "ja", destinationLanguage: "en")
    var patch = PostPatch(id: postID)
    patch.content = .value(content("今日リリース"))
    patch.translation = .value(translation)
    var delta = EntityDelta()
    delta.posts = [patch]
    try store.apply(delta, account: a, order: 1)
    #expect(store.post(account: a, id: postID)?.translation == translation)
    patch = PostPatch(id: postID)
    patch.content = .value(content("今日リリース", revision: "response-2"))
    delta.posts = [patch]
    try store.apply(delta, account: a, order: 2)
    #expect(store.post(account: a, id: postID)?.translation == translation)
    patch.content = .value(content("今日リリースしました", revision: "response-3"))
    delta.posts = [patch]
    try store.apply(delta, account: a, order: 3)
    #expect(store.post(account: a, id: postID)?.translation == nil)
    patch.translation = .value(translation)
    delta.posts = [patch]
    try store.apply(delta, account: a, order: 4)
    #expect(store.post(account: a, id: postID)?.translation == translation)
    #expect(store.post(account: b, id: postID) == nil)
    patch = PostPatch(id: postID)
    patch.translation = .null
    delta.posts = [patch]
    try store.apply(delta, account: a, order: 5)
    #expect(store.post(account: a, id: postID)?.translation == nil)
  }

  @Test func test_MODEL_07_partialFieldsAndViewerChangesAdvanceProjectionRevision() throws {
    var store = EntityStore()
    var patch = PostPatch(id: postID)
    patch.content = .value(content("body"))
    patch.counts[.likes] = .value(2)
    var delta = EntityDelta()
    delta.posts = [patch]
    try store.apply(delta, account: a, order: 1)
    let first = try #require(store.posts(account: a)[postID])
    patch.content = .value(content("body", revision: "response-2"))
    delta.posts = [patch]
    try store.apply(delta, account: a, order: 2)
    #expect(store.posts(account: a)[postID]?.revision == first.revision)
    patch = PostPatch(id: postID)
    patch.counts[.likes] = .value(3)
    delta.posts = [patch]
    try store.apply(delta, account: a, order: 3)
    let counted = try #require(store.posts(account: a)[postID])
    #expect(counted.revision > first.revision)
    #expect(counted.post.content == first.post.content)
    delta.posts = []
    delta.postViewers = [PostViewerPatch(account: a, post: postID, fields: [.liked: .value(true)])]
    try store.apply(delta, account: a, order: 4)
    let liked = try #require(store.posts(account: a)[postID])
    #expect(liked.revision > counted.revision)
    #expect(liked.post.contentRevision == counted.post.contentRevision)
    patch.content = .null
    patch.counts[.likes] = .missing
    delta.posts = [patch]
    delta.postViewers = []
    try store.apply(delta, account: a, order: 5)
    #expect(store.posts(account: a)[postID]?.post.content == nil)
    #expect(store.posts(account: a)[postID]?.post.counts[.likes] == 3)
    #expect(store.posts(account: a).count == 1)
  }

  @Test func fieldOrderingRejectsOldValuesButAllowsPreviouslyUnknownFields() throws {
    var store = EntityStore()
    var recent = PostPatch(id: postID)
    recent.content = .value(content("new"))
    recent.counts[.likes] = .value(9)
    var delta = EntityDelta()
    delta.posts = [recent]
    try store.apply(delta, account: a, order: 10)
    var old = PostPatch(id: postID)
    old.content = .value(content("old"))
    old.counts[.likes] = .value(1)
    old.source = .value("historical source")
    delta.posts = [old]
    try store.apply(delta, account: a, order: 1)
    let record = try #require(store.posts(account: a)[postID]?.post)
    #expect(record.content == content("new"))
    #expect(record.counts[.likes] == 9)
    #expect(record.source == "historical source")
  }

  @Test func test_STORAGE_03_profileAndRelationshipFreshnessAndOrderingAreIndependent() throws {
    var store = EntityStore()
    let past = Date(timeIntervalSince1970: 1)
    let present = Date(timeIntervalSince1970: 10)
    var profile = UserPatch(id: userID, fetchedAt: past)
    profile.name = .value("Name")
    profile.username = .value("handle")
    var delta = EntityDelta()
    delta.users = [profile]
    delta.relationships = [
      RelationshipPatch(
        account: a, user: userID, fetchedAt: past, fields: [.following: .value(false)])
    ]
    try store.apply(delta, account: a, order: 1)
    let first = try #require(store.users(account: a)[userID])
    delta = EntityDelta()
    delta.relationships = [
      RelationshipPatch(
        account: a, user: userID, fetchedAt: present, fields: [.following: .value(true)])
    ]
    try store.apply(delta, account: a, order: 3)
    // A profile request started before the follow completes afterwards.
    profile.bio = .value("updated bio")
    delta.users = [profile]
    delta.relationships = [
      RelationshipPatch(
        account: a, user: userID, fetchedAt: past, fields: [.following: .value(false)])
    ]
    try store.apply(delta, account: a, order: 2)
    #expect(store.relationship(account: a, user: userID)?.fields[.following] == true)
    #expect(store.relationship(account: a, user: userID)?.fetchedAt == present)
    #expect(store.users(account: a)[userID]?.fetchedAt == past)
    #expect(store.users(account: a)[userID]?.contentRevision != first.contentRevision)
    let beforeStub = store.users(account: a)[userID]
    delta = EntityDelta()
    delta.users = [UserPatch(id: userID, fetchedAt: present)]
    delta.relationships = [
      RelationshipPatch(
        account: a, user: userID, fetchedAt: Date(timeIntervalSince1970: 20),
        fields: [.following: .missing])
    ]
    try store.apply(delta, account: a, order: 4)
    #expect(store.users(account: a)[userID] == beforeStub)
    #expect(store.relationship(account: a, user: userID)?.fetchedAt == present)
    var refreshed = UserPatch(id: userID, fetchedAt: present)
    refreshed.name = .value("Name")
    refreshed.username = .value("handle")
    delta.users = [refreshed]
    try store.apply(delta, account: a, order: 5)
    #expect(store.users(account: a)[userID]?.fetchedAt == present)
    #expect(store.users(account: a)[userID]?.contentRevision == beforeStub?.contentRevision)
  }

  @Test func test_MODEL_04_TIMELINE_07_occurrencesShareBodyAndKeepRepostContext() async throws {
    let store = TimelineStore()
    let account = AccountRef(id: a, sessionGeneration: 1)
    let query = QueryIdentity(account: a, timeline: .home)
    let binding = try await store.bind(slotID: UUID(), query: query, account: account)
    let ticket = try await store.begin(.refresh, binding: binding)
    var post = PostPatch(id: postID)
    post.content = .value(content("shared original"))
    var delta = EntityDelta()
    delta.posts = [post, post]
    let entries = (1...2).map { n in
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "repost-\(n)"), sortIndex: "opaque-\(n)",
        content: .item(
          .post(
            .present(postID),
            repost: RepostContext(
              outerPost: PostIdentity(postID: "outer-\(n)"),
              actor: UserIdentity(userID: "actor-\(n)"), original: .present(postID)))))
    }
    try await store.commit(
      NormalizedBatch(
        entities: delta,
        patch: TimelinePatch(query: query, direction: .refresh, instructions: [.add(entries)]),
        issues: []), ticket: ticket,
      lease: RequestLease(
        credential: CredentialRef(account: account, audience: .xWeb, mode: .cookie, revision: 1),
        queryGeneration: ticket.generation))
    let snapshot = try await store.snapshot(binding)
    #expect(snapshot.posts.count == 1)
    #expect(snapshot.state.entries == entries)
    let occurrences = snapshot.state.entries.flatMap(\.occurrences)
    #expect(Set(occurrences).count == 2)
    #expect(Set(occurrences.map(\.post)).count == 1)
  }

  @Test func accountPartitionsDoNotExposePrivatePostsOrViewerState() throws {
    var store = EntityStore()
    var post = PostPatch(id: postID)
    post.content = .value(content("account A private body"))
    var delta = EntityDelta()
    delta.posts = [post]
    delta.postViewers = [PostViewerPatch(account: a, post: postID, fields: [.liked: .value(true)])]
    try store.apply(delta, account: a, order: 1)
    #expect(store.posts(account: b).isEmpty)
    post.content = .value(content("account B body"))
    delta.posts = [post]
    delta.postViewers = [PostViewerPatch(account: b, post: postID, fields: [.liked: .value(false)])]
    try store.apply(delta, account: b, order: 2)
    #expect(store.posts(account: a)[postID]?.viewer.fields[.liked] == true)
    #expect(store.posts(account: b)[postID]?.viewer.fields[.liked] == false)
    #expect(store.posts(account: a)[postID]?.post.content == content("account A private body"))
    store.remove(account: a)
    #expect(store.posts(account: a).isEmpty)
    #expect(store.posts(account: b).count == 1)
  }

  @Test func contentDisclosureMergesClearsAndKeepsOlderResponsesOut() throws {
    var store = EntityStore()
    var patch = PostPatch(id: postID)
    patch.disclosure = .value(
      ContentDisclosure(paidPromotion: true, aiGeneratedMedia: true))
    var delta = EntityDelta()
    delta.posts = [patch]
    try store.apply(delta, account: a, order: 1)
    #expect(store.posts(account: a)[postID]?.post.disclosure?.paidPromotion == true)
    patch.disclosure = .missing
    delta.posts = [patch]
    try store.apply(delta, account: a, order: 2)
    #expect(store.posts(account: a)[postID]?.post.disclosure?.aiGeneratedMedia == true)
    patch.disclosure = .null
    delta.posts = [patch]
    try store.apply(delta, account: a, order: 3)
    #expect(store.posts(account: a)[postID]?.post.disclosure == nil)
    patch.disclosure = .value(ContentDisclosure(paidPromotion: true, aiGeneratedMedia: false))
    delta.posts = [patch]
    try store.apply(delta, account: a, order: 1)
    #expect(store.posts(account: a)[postID]?.post.disclosure == nil)
  }

  @Test func mediaWarningWrapperKeepsThePostAndItsDeclarationsVisible() throws {
    let profile = try NormalizationProfile(
      name: "synthetic", version: 1, timelinePath: [], indexUnit: .unicodeScalar)
    let context = NormalizationContext(
      query: QueryIdentity(account: a, timeline: .home), direction: .refresh,
      responseRevision: "synthetic")
    func tweet() -> JSONValue {
      .object([
        "__typename": .string("Tweet"), "rest_id": .string(postID.postID),
        "legacy": .object([
          "id_str": .string(postID.postID), "user_id_str": .string("synthetic-owner"),
          "conversation_id_str": .string(postID.postID), "full_text": .string("Synthetic warning"),
        ]),
        "content_disclosure": .object([
          "advertising_disclosure": .object(["is_paid_promotion": .bool(true)])
        ]),
      ])
    }
    func state(_ wrapper: JSONValue) throws -> NormalizationState {
      var value = NormalizationState(profile: profile, context: context)
      _ = try value.post(wrapper, depth: 0, visited: [])
      return value
    }
    var inner = try #require(tweet().objectValue)
    inner.removeValue(forKey: "__typename")
    let warning = JSONValue.object([
      "__typename": .string("TweetWithVisibilityResults"), "tweet": .object(inner),
      "mediaVisibilityResults": .object([
        "blurred_image_interstitial": .object([
          "title": .object(["text": .string("Content warning: Adult Content")]),
          "text": .object(["text": .string("X labeled this post.")]),
        ])
      ]),
    ])
    var store = EntityStore()
    try store.apply(try state(warning).entities, account: a, order: 1)
    let usable = try #require(store.posts(account: a)[postID])
    #expect(usable.viewer.visibility == .visible)
    #expect(usable.post.disclosure?.paidPromotion == true)
    #expect(usable.post.mediaWarning?.title == "Content warning: Adult Content")

    for emptyVisibility in [
      JSONValue.object([:]),
      .object(["synthetic_future_visibility": .object([:])]),
    ] {
      var hidden = inner
      hidden["__typename"] = .string("Tweet")
      let wrapper = JSONValue.object([
        "__typename": .string("TweetWithVisibilityResults"), "tweet": .object(inner),
        "mediaVisibilityResults": emptyVisibility,
      ])
      var next = EntityStore()
      try next.apply(try state(wrapper).entities, account: a, order: 1)
      let limited = try #require(next.posts(account: a)[postID])
      #expect(limited.post.mediaWarning == nil)
      if case .limited = limited.viewer.visibility {
      } else {
        Issue.record("empty visibility became usable")
      }
    }
  }

  @Test func warningWrapperUsesNormalizedCompletenessAndUnionsRestrictions() throws {
    let profile = try NormalizationProfile(
      name: "synthetic", version: 1, timelinePath: [], indexUnit: .unicodeScalar)
    let context = NormalizationContext(
      query: QueryIdentity(account: a, timeline: .home), direction: .refresh,
      responseRevision: "synthetic")
    let warning = JSONValue.object([
      "blurred_image_interstitial": .object([
        "title": .object(["text": .string("Synthetic warning")]),
        "text": .object(["text": .string("Synthetic body")]),
      ])
    ])
    let full = JSONValue.object([
      "__typename": .string("Tweet"), "rest_id": .string(postID.postID),
      "core": .object([
        "user_results": .object([
          "result": .object([
            "__typename": .string("User"), "rest_id": .string("synthetic-owner"),
          ])
        ])
      ]),
      "legacy": .object([
        "id_str": .string(postID.postID), "user_id_str": .string("synthetic-owner"),
        "conversation_id_str": .string(postID.postID),
        "full_text": .string("Synthetic complete body"),
      ]),
    ])
    func wrapper(_ inner: JSONValue, restricted: Bool = false) -> JSONValue {
      var object: [String: JSONValue] = [
        "__typename": .string("TweetWithVisibilityResults"), "tweet": inner,
        "mediaVisibilityResults": warning,
      ]
      if restricted {
        object["interstitial"] = .object(["text": .object(["text": .string("Restricted")])])
      }
      return .object(object)
    }
    func normalized(_ wrappers: [JSONValue]) throws -> PostProjection? {
      var state = NormalizationState(profile: profile, context: context)
      for value in wrappers { _ = try state.post(value, depth: 0, visited: []) }
      var store = EntityStore()
      try store.apply(state.entities, account: a, order: 1)
      return store.posts(account: a)[postID]
    }
    var noAuthor = try #require(full.objectValue)
    noAuthor["core"] = .object(["user_results": .null])
    var noBody = try #require(full.objectValue)
    noBody["details"] = .object(["full_text": .null])
    for (name, inner) in [
      ("higher-priority-author-null", JSONValue.object(noAuthor)),
      ("higher-priority-body-null", JSONValue.object(noBody)),
    ] {
      let value = try #require(try normalized([wrapper(inner)]))
      if case .limited = value.viewer.visibility {
      } else {
        Issue.record("\(name) became visible")
      }
    }
    for order in [[false, true], [true, false]] {
      let value = try #require(
        try normalized(order.map { wrapper(full, restricted: $0) }))
      if case .limited = value.viewer.visibility {
      } else {
        Issue.record("duplicate restriction order \(order) became visible")
      }
    }
  }

  @Test func sameResponseRestrictionUnionDoesNotDependOnOccurrenceOrder() throws {
    let profile = try NormalizationProfile(
      name: "synthetic", version: 1, timelinePath: [], indexUnit: .unicodeScalar)
    let context = NormalizationContext(
      query: QueryIdentity(account: a, timeline: .home), direction: .refresh,
      responseRevision: "synthetic")
    func tweet() -> JSONValue {
      .object([
        "__typename": .string("Tweet"), "rest_id": .string(postID.postID),
        "core": .object([
          "user_results": .object([
            "result": .object([
              "__typename": .string("User"), "rest_id": .string("synthetic-owner"),
            ])
          ])
        ]),
        "legacy": .object([
          "id_str": .string(postID.postID), "user_id_str": .string("synthetic-owner"),
          "conversation_id_str": .string(postID.postID),
          "full_text": .string("Synthetic complete body"),
        ]),
      ])
    }
    func wrapper(_ visibility: JSONValue, restricted: Bool = false) -> JSONValue {
      var object: [String: JSONValue] = [
        "__typename": .string("TweetWithVisibilityResults"), "tweet": tweet(),
        "mediaVisibilityResults": visibility,
      ]
      if restricted {
        object["interstitial"] = .object(["text": .object(["text": .string("Restricted")])])
      }
      return .object(object)
    }
    let warning = JSONValue.object([
      "blurred_image_interstitial": .object([
        "title": .object(["text": .string("Synthetic warning")])
      ])
    ])
    let empty = wrapper(.object([:]))
    let unknown = wrapper(.object(["synthetic_future_visibility": .object([:])]))
    let restricted = wrapper(warning, restricted: true)
    let plain = tweet()
    let cases: [(String, JSONValue, JSONValue)] = [
      ("empty-then-valid", empty, wrapper(warning)),
      ("valid-then-empty", wrapper(warning), empty),
      ("unknown-then-valid", unknown, wrapper(warning)),
      ("valid-then-unknown", wrapper(warning), unknown),
      ("restricted-then-plain", restricted, plain),
      ("plain-then-restricted", plain, restricted),
    ]
    for (name, first, second) in cases {
      var state = NormalizationState(profile: profile, context: context)
      _ = try state.post(first, depth: 0, visited: [])
      _ = try state.post(second, depth: 0, visited: [])
      var store = EntityStore()
      try store.apply(state.entities, account: a, order: 1)
      let value = try #require(store.posts(account: a)[postID])
      if case .limited = value.viewer.visibility {
      } else {
        Issue.record("\(name) became visible")
      }
    }
  }

  @Test func warningWrapperNeedsAuthorAndTextAndRejectsOtherRestrictions() throws {
    let profile = try NormalizationProfile(
      name: "synthetic", version: 1, timelinePath: [], indexUnit: .unicodeScalar)
    func context(_ revision: String) -> NormalizationContext {
      NormalizationContext(
        query: QueryIdentity(account: a, timeline: .home), direction: .refresh,
        responseRevision: revision)
    }
    let warning = JSONValue.object([
      "blurred_image_interstitial": .object([
        "title": .object(["text": .string("Synthetic warning")]),
        "text": .object(["text": .string("Synthetic body")]),
      ])
    ])
    func complete() -> JSONValue {
      .object([
        "__typename": .string("Tweet"), "rest_id": .string(postID.postID),
        "core": .object([
          "user_results": .object([
            "result": .object([
              "__typename": .string("User"), "rest_id": .string("synthetic-owner"),
            ])
          ])
        ]),
        "legacy": .object([
          "id_str": .string(postID.postID), "user_id_str": .string("synthetic-owner"),
          "conversation_id_str": .string(postID.postID),
          "full_text": .string("Synthetic complete body"),
        ]),
      ])
    }
    func wrapper(_ inner: JSONValue, restricted: Bool = false) -> JSONValue {
      var object: [String: JSONValue] = [
        "__typename": .string("TweetWithVisibilityResults"), "tweet": inner,
        "mediaVisibilityResults": warning,
      ]
      if restricted {
        object["interstitial"] = .object(["text": .object(["text": .string("Restricted")])])
      }
      return .object(object)
    }
    func normalize(_ value: JSONValue, order: UInt64, into store: inout EntityStore) throws {
      var state = NormalizationState(profile: profile, context: context("synthetic-\(order)"))
      _ = try state.post(value, depth: 0, visited: [])
      try store.apply(state.entities, account: a, order: order)
    }
    var cold = EntityStore()
    try normalize(wrapper(.object(["rest_id": .string(postID.postID)])), order: 1, into: &cold)
    let coldPost = try #require(cold.posts(account: a)[postID])
    #expect(coldPost.post.mediaWarning == nil)
    if case .limited = coldPost.viewer.visibility {
    } else {
      Issue.record("incomplete inner visible")
    }

    var warm = EntityStore()
    try normalize(complete(), order: 1, into: &warm)
    try normalize(wrapper(.object(["rest_id": .string(postID.postID)])), order: 2, into: &warm)
    let warmPost = try #require(warm.posts(account: a)[postID])
    #expect(warmPost.post.mediaWarning == nil)
    if case .limited = warmPost.viewer.visibility {
    } else {
      Issue.record("identity-only wrapper exposed a warm body")
    }

    var restricted = EntityStore()
    try normalize(wrapper(complete(), restricted: true), order: 1, into: &restricted)
    let restrictedPost = try #require(restricted.posts(account: a)[postID])
    #expect(restrictedPost.post.mediaWarning == nil)
    if case .limited = restrictedPost.viewer.visibility {
    } else {
      Issue.record("additional restriction became visible")
    }
  }

  /// A partial media object states no tags and no source; the earlier attribution stays until
  /// a response states otherwise, and an explicit empty tag list still clears it.
  @Test func partialMediaKeepsKnownTagsAndSourceUntilRestated() throws {
    let mediaID = MediaIdentity.remote("9")
    let person = try #require(
      MediaTaggedUser(user: UserIdentity(userID: "1"), name: "Tag", username: "tag"))
    let tagged = Media(
      id: mediaID, kind: .image, previewURL: nil, alt: nil, width: nil, height: nil,
      durationMilliseconds: nil, variants: [], taggedUsers: [person])
    let partial = Media(
      id: mediaID, kind: .image, previewURL: nil, alt: nil, width: nil, height: nil,
      durationMilliseconds: nil, variants: [], taggedUsers: nil)
    let merged = EntityStore.mergeMediaAttribution([partial], previous: [tagged])
    #expect(merged.first?.taggedUsers?.map(\.user.userID) == ["1"])
    let cleared = EntityStore.mergeMediaAttribution(
      [
        Media(
          id: mediaID, kind: .image, previewURL: nil, alt: nil, width: nil, height: nil,
          durationMilliseconds: nil, variants: [], taggedUsers: [])
      ], previous: [tagged])
    #expect(cleared.first?.taggedUsers?.isEmpty == true)

    let source = MediaSourceVideo(
      post: PostIdentity(postID: "5"), author: UserIdentity(userID: "6"), username: "author")
    let video = Media(
      id: mediaID, kind: .video, previewURL: nil, alt: nil, width: nil, height: nil,
      durationMilliseconds: nil, variants: [], sourceVideo: source)
    let kept = EntityStore.mergeMediaAttribution([partial], previous: [video])
    #expect(kept.first?.sourceVideo == source)
    // A different media identity never inherits anything.
    let other = Media(
      id: .remote("10"), kind: .video, previewURL: nil, alt: nil, width: nil, height: nil,
      durationMilliseconds: nil, variants: [], sourceVideo: nil)
    let untouched = EntityStore.mergeMediaAttribution([other], previous: [video])
    #expect(untouched.first?.sourceVideo == nil)
  }
}
