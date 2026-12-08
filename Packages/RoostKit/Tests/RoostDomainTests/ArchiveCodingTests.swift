import Foundation
import RoostIdentity
import RoostProtocol
import RoostText
import Testing

@testable import RoostDomain

@Suite(.timeLimit(.minutes(1))) struct ArchiveCodingTests {
  static func archive() throws -> TimelineArchive {
    let account = AccountID(userID: "archive-fixture-viewer")
    let author = UserIdentity(userID: "archive-fixture-author")
    let first = PostIdentity(postID: "post-opaque-01")
    let second = PostIdentity(postID: "post-opaque-02")
    let third = PostIdentity(postID: "post-opaque-03")
    let query = QueryIdentity(account: account, timeline: .home)
    let url = try #require(URL(string: "https://example.invalid/archive"))
    let time = Date(timeIntervalSince1970: 1_790_000_000)
    let text = TextDocument(
      rawText: "Archive fixture 🐦", textRevision: "opaque-revision", indexUnit: .utf16,
      entities: [
        .init(range: .init(0, 7), kind: .bold, textRevision: "opaque-revision"),
        .init(
          range: .init(8, 15), kind: .url, textRevision: "opaque-revision",
          rawURL: url.absoluteString,
          expandedURL: url.absoluteString, display: "archive", value: "value", targetID: "target",
          associatedAttachment: true),
      ],
      displayEdits: [
        .init(range: .init(8, 15), replacement: "saved", textRevision: "opaque-revision")
      ])
    let variants = [MediaVariant(url: url, contentType: "video/mp4", bitrate: 256000)]
    let media = [
      Media(
        id: .remote("media-opaque"), kind: .video, previewURL: url, alt: "fixture ALT",
        width: 640, height: 480, durationMilliseconds: 1500, variants: variants),
      Media(
        id: .temporary(post: first, position: 1), kind: .unknown("future-media"), previewURL: nil,
        alt: nil, width: nil, height: nil, durationMilliseconds: nil, variants: []),
    ]
    let source = ReadingSource(url: url, label: "Fixture source")
    let article = ArticlePreview(
      id: "article-opaque", title: "Fixture article", preview: "Preview",
      body: .init(
        blocks: [
          .init(
            id: "block-opaque", kind: .numbered, text: text, media: media,
            sources: [source], ordinal: 2, headingLevel: nil)
        ], cover: media[0]),
      readingStatus: .full, fetchedAt: time)
    let note = CommunityNoteContext(
      id: "note-opaque", title: "Context", text: "Note", explanation: nil,
      sources: [source], url: url, fetchedAt: time)
    let cardImage = PostCard.Image(url: url, width: 50, height: 40, alt: "Choice ALT")
    let poll = PostPoll(
      id: "card://opaque",
      choices: [.init(id: "choice-opaque", label: "Choice", votes: nil, image: cardImage)],
      endsAt: time, durationMinutes: 60, countsAreFinal: false, name: "poll-choice-images",
      api: "poll-api",
      selectedChoiceID: "choice-opaque", selectionIsValid: true)
    var post = PostRecord(id: first)
    post.contentRevision = 23
    post.author = author
    post.content = .note(text)
    post.articlePreview = article
    post.communityNote = .provided(note)
    post.card = .init(
      kind: .poll, url: url, title: "Card", summary: "Summary", image: cardImage, poll: poll)
    post.createdAt = time
    post.source = "fixture-source"
    post.counts = [.likes: 0, .views: 9_007_199_254_740_993]
    post.media = media
    post.quote = .limited(second, reason: .cycle)
    post.repost = .present(second)
    post.replyTo = second
    post.replyAuthor = author
    post.conversation = third
    post.translatable = false
    post.translation = .init(
      text: "Translated fixture", sourceLanguage: "ja", destinationLanguage: "en")
    let history = try #require(PostEditHistory(versions: [first, second], containing: first))
    post.editHistory = history
    var old = PostRecord(id: second)
    old.content = .article(article)
    old.author = author
    old.communityNote = .unavailable
    old.card = .init(kind: .unknown("future-card"), url: url)
    var plain = PostRecord(id: third)
    plain.content = .plain(text)
    plain.author = author
    var viewer = ViewerState(account: account)
    viewer.revision = 24
    viewer.fields = [.liked: false, .reposted: true]
    viewer.visibility = .historicalVersion
    let version = PostProjectionVersion(
      store: try #require(UUID(uuidString: "00000000-0000-4000-8000-000000000001")), revision: 25)
    let projections = [post, old, plain].map {
      PostProjection(post: $0, viewer: viewer, version: version)
    }
    var user = UserRecord(id: author)
    user.contentRevision = 26
    user.fetchedAt = time
    user.name = "Fixture author"
    user.username = "fixture_author"
    user.avatarURL = url
    user.bio = "Fixture bio"
    user.location = "Fixture location"
    user.website = url
    user.joinedAt = time
    user.protected = false
    user.knownProfileDetails = ["banner", "protected"]
    user.followers = 0
    user.following = nil
    user.posts = 3
    user.visibility = .unknown("future-user")
    var relationship = UserRelationship(account: account, user: author)
    relationship.revision = 27
    relationship.fetchedAt = time
    relationship.fields = [.following: true, .blocked: false]
    let notification = TimelineNotification(
      id: "notification-opaque", icon: "bell", message: text,
      targets: [.present(first), .unavailable(nil, reason: nil)], actors: [author], createdAt: time)
    let items: [TimelineItemContent] = [
      .post(
        .present(first), repost: .init(outerPost: third, actor: author, original: .present(second))),
      .user(author),
      .list(
        .init(
          id: "list-opaque", name: "Fixture list", description: "Description", isPrivate: false,
          memberCount: 0, ownerUsername: "fixture_author", subscriberCount: nil, following: false,
          ownerID: author.userID)),
      .community(
        .init(
          id: "community-opaque", name: "Fixture community", memberCount: 0, role: "NonMember",
          description: nil, rules: [.init(name: "Rule", description: nil)], joinPolicy: "Open",
          joinActionType: nil,
          joinActionReason: nil, question: "Question")),
      .topic(.init(id: "topic-opaque", name: "Topic", tabLabel: "Tab", iconName: nil)),
      .cursor(.unknown("future-position"), .init(token: "opaque-token", context: "opaque-context")),
      .notification(notification), .label("Label"), .tile(title: "Tile", link: url),
      .unknown(rawType: "future-item", link: nil),
      .post(.tombstone(second, text: "Unavailable"), repost: nil),
      .post(.unknown(nil, rawType: "future-reference"), repost: nil),
    ]
    var state = TimelineState(query: query)
    state.entries = items.enumerated().map { index, item in
      TimelineEntry(
        id: .init(query: query, entryID: "entry-\(index)"), sortIndex: "opaque-sort-\(index)",
        content: .item(item), pinned: index == 0)
    }
    state.entries.append(
      .init(
        id: .init(query: query, entryID: "module-opaque"), sortIndex: "module-sort",
        content: .module([.init(id: "child-opaque", content: .post(.present(third), repost: nil))]),
        purpose: .followRecommendation))
    state.cursors = [
      .bottom: .init(token: "opaque-bottom"),
      .gap("gap-opaque"): .init(token: "opaque-gap", context: "gap-context"),
    ]
    state.viewport = .init(entryID: "entry-0", offset: 1.25)
    state.fetchedAt = time
    state.loads[.append] = .exhausted
    state.unreadEntries = ["entry-6": true]
    state.windowCheckpoints = [
      .init(
        direction: .append, cursor: .init(token: "opaque-bottom"), entryID: "entry-0", childID: nil)
    ]
    let binding = TimelineBinding(
      slotID: UUID(), identity: UUID(), query: query,
      account: .init(id: account, sessionGeneration: 1))
    return TimelineArchive(
      snapshot: .init(
        binding: binding, state: state,
        posts: Dictionary(uniqueKeysWithValues: projections.map { ($0.post.id, $0) }),
        users: [author: user],
        relationships: [author: relationship], removedReposts: [.init(postID: "removed-opaque")],
        deletedPosts: [.init(postID: "deleted-opaque")], deletedLists: ["deleted-list-opaque"]))
  }
  static func encoded() throws -> [String: Any] {
    let data = try JSONEncoder().encode(archive())
    return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
  }

  @Test func everySupportedValueRoundTripsThroughJSON() throws {
    let value = try Self.archive()
    #expect(
      try JSONDecoder().decode(TimelineArchive.self, from: JSONEncoder().encode(value)) == value)
  }

  @Test func omittedOptionalReadFactsRemainUnknownRatherThanInventingDefaults() throws {
    var json = try Self.encoded()
    for key in [
      "exhaustedDirections", "unreadEntries", "relationships", "removedReposts", "deletedPosts",
      "deletedLists", "windowCheckpoints", "windowWasTrimmed",
    ] {
      json.removeValue(forKey: key)
    }
    let value = try JSONDecoder().decode(
      TimelineArchive.self, from: JSONSerialization.data(withJSONObject: json))
    #expect(
      value.exhaustedDirections == nil && value.unreadEntries == nil && value.relationships == nil)
    #expect(value.deletedPosts == nil && value.removedReposts == nil && value.deletedLists == nil)
    #expect(value.windowCheckpoints == nil && value.windowWasTrimmed == nil)
  }

  @Test func nonemptyWindowBoundariesAndGapsRoundTrip() throws {
    var json = try Self.encoded()
    let checkpoints = try #require(json["windowCheckpoints"] as? [[String: Any]])
    let checkpoint = try #require(checkpoints.first)
    json["earlierWindow"] = checkpoint
    json["laterWindow"] = checkpoint
    json["windowGaps"] = ["module-opaque": ["gap-opaque"]]
    json["windowWasTrimmed"] = true
    let value = try JSONDecoder().decode(
      TimelineArchive.self, from: JSONSerialization.data(withJSONObject: json))
    let restored = try JSONDecoder().decode(TimelineArchive.self, from: JSONEncoder().encode(value))
    #expect(restored == value && restored.windowWasTrimmed == true)
    #expect(restored.earlierWindow != nil && restored.laterWindow != nil)
    #expect(restored.windowGaps == ["module-opaque": ["gap-opaque"]])
  }

  @Test func invalidStoredEditHistoryIsRejectedInsteadOfSilentlyDroppingIt() throws {
    var json = try Self.encoded()
    var posts = try #require(json["posts"] as? [[String: Any]])
    let index = try #require(
      posts.firstIndex { ($0["post"] as? [String: Any])?["editHistory"] != nil })
    var post = try #require(posts[index]["post"] as? [String: Any])
    let identity: [String: Any] = ["provider": "x", "postID": "duplicate"]
    post["editHistory"] = ["versions": [identity, identity]]
    posts[index]["post"] = post
    json["posts"] = posts
    let data = try JSONSerialization.data(withJSONObject: json)
    #expect(throws: (any Error).self) { try JSONDecoder().decode(TimelineArchive.self, from: data) }
  }
}
