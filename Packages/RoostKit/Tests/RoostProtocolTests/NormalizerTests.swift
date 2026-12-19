import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import RoostText
import Testing

struct NormalizerTests {
  @Test func acknowledgedCreationKeepsContentAndAuthorAndRejectsAnotherIdentity() throws {
    let owner = AccountRef(id: AccountID(userID: "SYNTHETIC-owner"), sessionGeneration: 1)
    let post = PostIdentity(postID: "SYNTHETIC-created")
    let response: JSONValue = .object([
      "create_tweet": .object([
        "tweet_results": .object([
          "result": .object([
            "__typename": .string("Tweet"), "rest_id": .string(post.postID),
            "legacy": .object([
              "full_text": .string("Synthetic confirmed text"),
              "in_reply_to_status_id_str": .string("SYNTHETIC-parent"),
            ]),
            "core": .object([
              "user_results": .object([
                "result": .object([
                  "__typename": .string("User"), "rest_id": .string(owner.id.userID),
                  "core": .object([
                    "name": .string("Synthetic author"), "screen_name": .string("SyntheticUser"),
                  ]),
                ])
              ])
            ]),
          ])
        ])
      ])
    ])
    let created = try TimelineNormalizer.createdPost(response, post: post, owner: owner)
    let delta = try #require(created)
    #expect(
      delta.posts.first { $0.id == post }?.author == .value(UserIdentity(userID: owner.id.userID)))
    #expect(
      delta.posts.first { $0.id == post }?.replyTo
        == .value(PostIdentity(postID: "SYNTHETIC-parent")))
    #expect(delta.users.first?.username == .value("SyntheticUser"))
    #expect(
      try TimelineNormalizer.createdPost(
        response, post: PostIdentity(postID: "different"), owner: owner) == nil)
    #expect(
      try TimelineNormalizer.createdPost(
        response, post: post,
        owner: AccountRef(id: AccountID(userID: "other"), sessionGeneration: 1)) == nil)
  }

  @Test func acknowledgedCreationInterpretsEntityIndicesAsUnicodeScalars() throws {
    let owner = AccountRef(id: AccountID(userID: "SYNTHETIC-owner"), sessionGeneration: 1)
    let post = PostIdentity(postID: "SYNTHETIC-emoji-created")
    // "🎉 @alice": "🎉" is 1 Unicode scalar (2 UTF-16 code units), so "@alice" spans scalars [2, 8).
    let response: JSONValue = .object([
      "create_tweet": .object([
        "tweet_results": .object([
          "result": .object([
            "__typename": .string("Tweet"), "rest_id": .string(post.postID),
            "legacy": .object([
              "full_text": .string("🎉 @alice"),
              "entities": .object([
                "user_mentions": .array([
                  .object([
                    "screen_name": .string("alice"),
                    "indices": .array([.number(2), .number(8)]),
                  ])
                ])
              ]),
            ]),
            "core": .object([
              "user_results": .object([
                "result": .object([
                  "__typename": .string("User"), "rest_id": .string(owner.id.userID),
                  "core": .object([
                    "name": .string("Synthetic author"), "screen_name": .string("SyntheticUser"),
                  ]),
                ])
              ])
            ]),
          ])
        ])
      ])
    ])
    let delta = try #require(try TimelineNormalizer.createdPost(response, post: post, owner: owner))
    let postPatch = try #require(delta.posts.first { $0.id == post })
    guard case .value(.plain(let document)) = postPatch.content else {
      Issue.record("Expected normalized plain post document")
      return
    }
    #expect(document.indexUnit == .unicodeScalar)
    let rendered = TextRenderer.render(document)
    let run = try #require(rendered.runs.first)
    let range = try #require(
      Range(
        NSRange(location: run.utf16Range.start, length: run.utf16Range.length), in: rendered.text))
    #expect(String(rendered.text[range]) == "@alice")
  }
  @Test(arguments: [
    ("reply-recent-first", "recent", LoadDirection.refresh),
    ("reply-recent-older", "recent", LoadDirection.append),
    ("reply-likes-first", "likes", LoadDirection.refresh),
    ("reply-likes-older", "likes", LoadDirection.append),
  ])
  func capturedReplyModesNormalizeUnderTheirOwnQueryAndCursor(
    name: String, sort: String, direction: LoadDirection
  ) async throws {
    let url = try #require(
      Bundle.module.url(
        forResource: name, withExtension: "json", subdirectory: "Fixtures/XGQL-440"))
    let fixture = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
    #expect(fixture.at(["provenance"]) == .string("redacted-capture"))
    let query = QueryIdentity(
      account: AccountID(userID: "SYNTHETIC"), timeline: .post, owner: "SYNTHETIC", sort: sort)
    let result = try await TimelineResponseShape.urt.normalize(
      try #require(fixture.at(["payload"])),
      profile: try NormalizationProfile(
        name: "reply-mode", version: 2,
        timelinePath: ["data", "threaded_conversation_with_injections_v2"],
        indexUnit: .unicodeScalar),
      context: NormalizationContext(query: query, direction: direction, responseRevision: name))
    let entries = result.patch.instructions.flatMap { instruction -> [TimelineEntry] in
      if case .add(let added) = instruction { return added }
      return []
    }
    #expect(!entries.isEmpty && !result.entities.posts.isEmpty)
    #expect(entries.allSatisfy { $0.id.query == query } && result.patch.query == query)
    guard case .value(let bottom)? = result.patch.cursors[.bottom] else {
      Issue.record("Missing captured Bottom cursor")
      return
    }
    #expect(!bottom.token.isEmpty)
    #expect(!result.issues.contains { [.missingIdentity, .invalidRoot].contains($0.reason) })
    if direction == .refresh {
      #expect(result.patch.instructions.contains(.terminate(.prepend)))
      #expect(!result.patch.instructions.contains(.terminate(.append)))
    } else {
      #expect(
        !result.patch.instructions.contains { if case .terminate = $0 { true } else { false } })
    }
  }

  @Test(arguments: [
    ("home-snoozed-first", LoadDirection.refresh, 38, 44, 47),
    ("home-snoozed-older", LoadDirection.append, 37, 39, 39),
    ("home-snoozed-refresh", LoadDirection.refresh, 37, 39, 39),
  ])
  func capturedSnoozedPagesKeepCountsCursorsAndQueryIdentity(
    name: String, direction: LoadDirection, entries: Int, posts: Int, users: Int
  ) async throws {
    let url = try #require(
      Bundle.module.url(
        forResource: name, withExtension: "json", subdirectory: "Fixtures/XGQL-351"))
    let fixture = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
    #expect(fixture.at(["provenance"]) == .string("redacted-capture"))
    let query = QueryIdentity(
      account: AccountID(userID: "SYNTHETIC"), timeline: .home, sort: "ranked",
      excludedTopicIDs: ["SYNTHETIC-TOPIC"])
    let result = try await TimelineResponseShape.urt.normalize(
      try #require(fixture.at(["payload"])),
      profile: try NormalizationProfile(
        name: "snoozed-home", version: 2, timelinePath: ["data", "home", "home_timeline_urt"],
        indexUnit: .unicodeScalar),
      context: NormalizationContext(query: query, direction: direction, responseRevision: name))
    let added = result.patch.instructions.flatMap { instruction -> [TimelineEntry] in
      if case .add(let values) = instruction { return values }
      return []
    }
    #expect(added.count == entries)
    // Entity patches include repost originals and nested quotes, not only visible entries.
    #expect(result.entities.posts.count == posts)
    #expect(result.entities.users.count == users)
    #expect(result.patch.query == query && added.allSatisfy { $0.id.query == query })
    #expect(Set(result.patch.cursors.keys) == [.top, .bottom])
    let masked: Set<String> = [
      "image_url", "created_at_ms", "count", "richtext_types", "direction",
    ]
    #expect(
      result.issues.allSatisfy {
        profileFieldWasRedacted($0)
          || $0.path == ["card", "url"]
          || masked.contains($0.path.last ?? "")
      }, "Diagnostics: \(result.issues)")
  }

  @Test func followRecommendationsRequireBothCapturedModuleMarkersAndOldEntriesStillDecode()
    async throws
  {
    // Marker pair observed in the official HomeTimeline capture; user payload is synthetic.
    func module(_ id: String, component: String, injection: String) -> JSONValue {
      .object([
        "entry_id": .string(id), "sort_index": .string("1"),
        "content": .object([
          "__typename": .string("TimelineTimelineModule"),
          "clientEventInfo": .object([
            "component": .string(component),
            "details": .object([
              "timelinesDetails": .object(["injectionType": .string(injection)])
            ]),
          ]),
          "items": .array([]),
        ]),
      ])
    }
    let result = try await normalize(
      response([
        module("recommendation", component: "suggest_who_to_follow", injection: "WhoToFollow"),
        module("ordinary", component: "people", injection: "WhoToFollow"),
        module("unknown", component: "suggest_who_to_follow", injection: "Unknown"),
      ]))
    let entries = result.patch.instructions.flatMap { instruction -> [TimelineEntry] in
      if case .add(let entries) = instruction { return entries }
      return []
    }
    #expect(entries.map(\.purpose) == [.followRecommendation, nil, nil])
    let captured = try #require(entries.first)
    let encoded = try JSONEncoder().encode(captured)
    #expect(
      try JSONDecoder().decode(TimelineEntry.self, from: encoded).purpose == .followRecommendation)
    var old = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    old.removeValue(forKey: "purpose")
    let decoded = try JSONDecoder().decode(
      TimelineEntry.self, from: JSONSerialization.data(withJSONObject: old))
    #expect(decoded.purpose == nil && decoded.content == captured.content)
  }

  @Test func articlePreviewDoesNotReplaceThePostCaption() async throws {
    var value = try #require(post("article-post", text: "Author caption").objectValue)
    value["article"] = .object([
      "article_results": .object([
        "result": .object([
          "rest_id": .string("article"), "title": .string("Title"),
          "preview_text": .string("Preview only"),
        ])
      ])
    ])
    let result = try await normalize(response([entry("a", post: .object(value))]))
    guard let patch = result.entities.posts.first, case .value(.plain(let caption)) = patch.content
    else {
      Issue.record("Caption lost")
      return
    }
    #expect(caption.rawText == "Author caption")
    guard case .value(let preview) = patch.articlePreview else {
      Issue.record("Article summary lost")
      return
    }
    #expect(
      preview.id == "article" && preview.title == "Title" && preview.preview == "Preview only")
    #expect(preview.body == nil && preview.readingStatus == .summary)
    #expect(preview.fetchedAt != nil)
  }

  /// X sometimes sends its translation with the post (`grok_translated_post_with_availability`,
  /// observed 2026-09-28): an available one is kept with its languages, an unavailable one reads
  /// as none, and `is_translatable` says whether X offers one at all.
  @Test func xTranslationsThatComeWithThePostAreKept() async throws {
    var translated = try #require(post("translated", text: "今日リリース").objectValue)
    translated["is_translatable"] = .bool(true)
    translated["grok_translated_post_with_availability"] = .object([
      "is_available": .bool(true),
      "data": .object([
        "translation": .string("Released today"), "source_language": .string("ja"),
        "destination_language": .string("en"), "entities": .object([:]),
        "associated_data": .object([:]),
      ]),
    ])
    var unavailable = try #require(post("unavailable", text: "明日").objectValue)
    unavailable["is_translatable"] = .bool(true)
    unavailable["grok_translated_post_with_availability"] = .object(["is_available": .bool(false)])
    var own = try #require(post("own", text: "Released").objectValue)
    own["is_translatable"] = .bool(false)
    let result = try await normalize(
      response([
        entry("a", post: .object(translated)), entry("b", post: .object(unavailable)),
        entry("c", post: .object(own)),
      ]))
    let patches = Dictionary(uniqueKeysWithValues: result.entities.posts.map { ($0.id.postID, $0) })
    #expect(
      patches["translated"]?.translation
        == .value(
          PostTranslation(
            text: "Released today", sourceLanguage: "ja", destinationLanguage: "en")))
    #expect(patches["translated"]?.translatable == .value(true))
    #expect(patches["unavailable"]?.translation == .null)
    #expect(patches["own"]?.translation == .missing)
    #expect(patches["own"]?.translatable == .value(false))
    #expect(!result.issues.contains { $0.path.first == "grok_translated_post_with_availability" })
  }

  @Test func instructionAndEntryBudgetsBoundOutputAndDiagnostics() async throws {
    let query = QueryIdentity(account: AccountID(userID: "reader"), timeline: .home)
    let profile = try NormalizationProfile(
      name: "small", version: 1, timelinePath: ["data", "timeline_response", "timeline"],
      indexUnit: .utf16, maximumEntries: 2)
    let raw = response((0..<100).map { entry("e\($0)", post: post("p\($0)")) })
    let result = try await TimelineNormalizer.normalize(
      raw, profile: profile,
      context: NormalizationContext(query: query, direction: .refresh, responseRevision: "fixture"))
    guard case .add(let entries) = result.patch.instructions.first else {
      Issue.record("Missing entries")
      return
    }
    #expect(entries.count == 2)
    #expect(result.issues.filter { $0.reason == .budgetExceeded }.count == 1)
  }

  @Test func bundledFixturesCoverNormalPartialAndMalformedResponses() async throws {
    for name in ["normal", "partial"] {
      let url = try #require(
        Bundle.module.url(
          forResource: name, withExtension: "json", subdirectory: "Fixtures/XGQL-053"))
      let fixture = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
      let payload = try #require(fixture.at(["payload"]))
      let result = try await normalize(payload)
      #expect(result.entities.posts.contains { $0.id.postID == "synthetic-post-1" })
      #expect(result.patch.cursors[.bottom] == .value(TimelineCursor(token: "opaque-next-cursor")))
      if name == "partial" { #expect(!result.issues.isEmpty) }
    }
    let badURL = try #require(
      Bundle.module.url(
        forResource: "malformed", withExtension: "json", subdirectory: "Fixtures/XGQL-053"))
    let bad = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: badURL))
    let payload = try #require(bad.at(["payload"]))
    await #expect(throws: NormalizationError.self) { try await normalize(payload) }
  }

  /// X's web conversation threads (TweetDetail) put replies in modules whose items are an
  /// untyped `{itemContent: …}` wrapper, observed on 2026-09-26; each reply is read as a post.
  @Test func webConversationModuleItemsAreReadAsPosts() async throws {
    let replies: [JSONValue] = ["r1", "r2"].map { id in
      .object([
        "entryId": .string("conversationthread-root-tweet-\(id)"),
        "item": .object([
          "itemContent": .object([
            "__typename": .string("TimelineTweet"), "itemType": .string("TimelineTweet"),
            "tweet_results": .object(["result": post(id)]),
          ])
        ]),
      ])
    }
    let module: JSONValue = .object([
      "entryId": .string("conversationthread-root"), "sortIndex": .string("2"),
      "content": .object([
        "__typename": .string("TimelineTimelineModule"),
        "entryType": .string("TimelineTimelineModule"),
        "displayType": .string("VerticalConversation"), "items": .array(replies),
      ]),
    ])
    let raw: JSONValue = .object([
      "data": .object([
        "threaded_conversation_with_injections_v2": .object([
          "instructions": .array([
            .object([
              "type": .string("TimelineAddEntries"),
              "entries": .array([entry("tweet-root", post: post("root")), module]),
            ])
          ])
        ])
      ])
    ])
    let profile = try NormalizationProfile(
      name: "web-detail", version: 1,
      timelinePath: ["data", "threaded_conversation_with_injections_v2"], indexUnit: .utf16)
    let result = try await TimelineNormalizer.normalize(
      raw, profile: profile,
      context: NormalizationContext(
        query: QueryIdentity(account: AccountID(userID: "synthetic-reader"), timeline: .post),
        direction: .refresh, responseRevision: "fixture-web-detail"))
    #expect(Set(result.entities.posts.map(\.id.postID)) == ["root", "r1", "r2"])
    #expect(!result.issues.contains { $0.reason == .unknownType })
  }

  /// A home timeline captured from X's web client on 2026-09-26 (XGQL-351, web operation
  /// og4a4SdSF3WiQkkwaPCdPg), redacted by `scripts/fixtures-redact.py`: every free string is
  /// masked and identities are consistently hashed. The web shape (camelCase entries, `legacy`
  /// fields) keeps its structure through the normalizer; the remaining issues all sit on
  /// fields the redaction masked.
  @Test func capturedWebHomeTimelineKeepsItsStructure() async throws {
    let url = try #require(
      Bundle.module.url(
        forResource: "home-web", withExtension: "json", subdirectory: "Fixtures/XGQL-351"))
    let fixture = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
    #expect(fixture.at(["provenance"])?.stringValue == "redacted-capture")
    let profile = try NormalizationProfile(
      name: "web-home", version: 1, timelinePath: ["data", "home", "home_timeline_urt"],
      indexUnit: .utf16)
    let result = try await TimelineNormalizer.normalize(
      try #require(fixture.at(["payload"])), profile: profile,
      context: NormalizationContext(
        query: QueryIdentity(account: AccountID(userID: "synthetic-reader"), timeline: .home),
        direction: .refresh, responseRevision: "fixture-web"))
    guard case .add(let entries) = result.patch.instructions.first else {
      Issue.record("The captured page has no entries")
      return
    }
    #expect(entries.count == 37)
    #expect(result.entities.posts.count == 35)
    #expect(result.entities.users.count == 35)
    #expect(
      result.entities.posts.allSatisfy {
        if case .value = $0.author { return true }
        return false
      })
    #expect(result.patch.cursors[.top] != nil && result.patch.cursors[.bottom] != nil)
    // Only masked fields report issues: never a lost identity, root or budget.
    #expect(
      !result.issues.contains {
        [.missingIdentity, .invalidRoot, .budgetExceeded].contains($0.reason)
      })
    let masked: Set<String> = ["image_url", "created_at_ms", "count", "richtext_types"]
    #expect(
      result.issues.allSatisfy {
        profileFieldWasRedacted($0)
          || $0.path == ["card", "url"]
          || masked.contains($0.path.last ?? "")
      }, "Diagnostics: \(result.issues)")
  }

  /// A conversation (XGQL-440 TweetDetail, web operation zoF7_t363wZyzylk-BLfZQ) and a single
  /// post (web TweetResultByRestId, Xl0tsHf4AzflMRjbw9e70A) captured on 2026-09-26 and
  /// redacted. Every reply in the thread's modules is read, and the single post keeps its
  /// author; issues only sit on masked fields.
  @Test func capturedWebConversationAndPostKeepTheirStructure() async throws {
    func load(_ name: String, _ folder: String) throws -> JSONValue {
      let url = try #require(
        Bundle.module.url(forResource: name, withExtension: "json", subdirectory: folder))
      let fixture = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
      #expect(fixture.at(["provenance"])?.stringValue == "redacted-capture")
      return try #require(fixture.at(["payload"]))
    }
    let context = NormalizationContext(
      query: QueryIdentity(account: AccountID(userID: "synthetic-reader"), timeline: .home),
      direction: .refresh, responseRevision: "fixture-web")
    let masked: Set<String> = [
      "image_url", "created_at_ms", "count", "richtext_types", "direction",
    ]
    let threadPayload = try load("detail-web", "Fixtures/XGQL-440")
    let thread = try await TimelineResponseShape.urt.normalize(
      threadPayload,
      profile: try NormalizationProfile(
        name: "web-detail", version: 1,
        timelinePath: ["data", "threaded_conversation_with_injections_v2"], indexUnit: .utf16),
      context: context)
    #expect(thread.entities.posts.count == 37)
    #expect(thread.entities.users.count == 37)
    #expect(
      thread.issues.allSatisfy {
        profileFieldWasRedacted($0)
          || $0.path == ["card", "url"]
          || masked.contains($0.path.last ?? "")
      }, "Diagnostics: \(thread.issues)")
    let singlePayload = try load("post-web", "Fixtures/web-TweetResultByRestId")
    let single = try await TimelineResponseShape.singlePost.normalize(
      singlePayload,
      profile: try NormalizationProfile(
        name: "web-post", version: 1, timelinePath: ["data", "tweetResult"], indexUnit: .utf16),
      context: context)
    #expect(single.entities.posts.count == 1)
    #expect(
      single.entities.posts.allSatisfy {
        if case .value = $0.author { return true }
        return false
      })
    #expect(
      single.issues.allSatisfy {
        profileFieldWasRedacted($0)
          || $0.path == ["card", "url"]
          || masked.contains($0.path.last ?? "")
      }, "Diagnostics: \(single.issues)")
  }

  /// Pages Roost itself read on 2026-09-26 through the reviewed web records in the Debug lab
  /// (two older home pages through the bottom cursor, three post threads), redacted by
  /// `scripts/fixtures-redact.py`. They are the enablement fixtures of XGQL-351 and XGQL-440
  /// together with the web client captures above.
  @Test(arguments: [
    ("home-roost-older-1", "Fixtures/XGQL-351", ["data", "home", "home_timeline_urt"]),
    ("home-roost-older-2", "Fixtures/XGQL-351", ["data", "home", "home_timeline_urt"]),
    ("thread-roost-1", "Fixtures/XGQL-440", ["data", "threaded_conversation_with_injections_v2"]),
    ("thread-roost-2", "Fixtures/XGQL-440", ["data", "threaded_conversation_with_injections_v2"]),
    ("thread-roost-3", "Fixtures/XGQL-440", ["data", "threaded_conversation_with_injections_v2"]),
  ])
  func pagesReadByRoostKeepTheirStructure(name: String, folder: String, path: [String])
    async throws
  {
    let url = try #require(
      Bundle.module.url(forResource: name, withExtension: "json", subdirectory: folder))
    let fixture = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
    #expect(fixture.at(["provenance"])?.stringValue == "redacted-capture")
    let result = try await TimelineResponseShape.urt.normalize(
      try #require(fixture.at(["payload"])),
      profile: try NormalizationProfile(
        name: "web-roost", version: 1, timelinePath: path, indexUnit: .unicodeScalar),
      context: NormalizationContext(
        query: QueryIdentity(account: AccountID(userID: "synthetic-reader"), timeline: .home),
        direction: .append, responseRevision: "fixture-roost"))
    guard
      case .add(let entries)? = result.patch.instructions.first(where: {
        if case .add = $0 { return true }
        return false
      })
    else {
      Issue.record("The page has no entries")
      return
    }
    #expect(entries.count >= 9)
    #expect(result.entities.posts.count >= 10)
    #expect(
      result.entities.posts.allSatisfy {
        if case .value = $0.author { return true }
        return false
      })
    #expect(!result.patch.cursors.isEmpty)
    let masked: Set<String> = [
      "image_url", "created_at_ms", "count", "richtext_types", "direction",
    ]
    #expect(
      result.issues.allSatisfy {
        profileFieldWasRedacted($0)
          || $0.path == ["card", "url"]
          || masked.contains($0.path.last ?? "")
      }, "Diagnostics: \(result.issues)")
  }

  /// Pages of the observed web operations (`Contracts/supplements.json`) from X's web client
  /// and from Roost's own lab reads on 2026-09-26, redacted: the Following home timeline (empty
  /// for the test account), the lists page, a public list and a public community in both sorts.
  /// Unknown module kinds (a lists prompt, community topic tiles) are diagnostics, never losses.
  @Test(arguments: [
    ("following-web", "Fixtures/RWEB-001", 0, 0), ("following-roost-1", "Fixtures/RWEB-001", 0, 0),
    ("following-roost-2", "Fixtures/RWEB-001", 0, 0), ("lists-web", "Fixtures/RWEB-002", 3, 0),
    ("lists-roost-1", "Fixtures/RWEB-002", 3, 0), ("lists-roost-2", "Fixtures/RWEB-002", 3, 0),
    ("list-web", "Fixtures/RWEB-003", 0, 90), ("list-roost-1", "Fixtures/RWEB-003", 0, 0),
    ("list-roost-2", "Fixtures/RWEB-003", 0, 1),
    ("community-top-web", "Fixtures/RWEB-004", 0, 10),
    ("community-latest-web", "Fixtures/RWEB-004", 0, 10),
    ("community-roost-latest", "Fixtures/RWEB-004", 0, 10),
    ("community-roost-older", "Fixtures/RWEB-004", 0, 10),
  ])
  func observedWebOperationPagesKeepTheirStructure(
    name: String, folder: String, lists: Int, posts: Int
  ) async throws {
    let paths: [String: [String]] = [
      "Fixtures/RWEB-001": ["data", "home", "home_timeline_urt"],
      "Fixtures/RWEB-002": ["data", "viewer", "list_management_timeline", "timeline"],
      "Fixtures/RWEB-003": ["data", "list", "tweets_timeline", "timeline"],
      "Fixtures/RWEB-004": [
        "data", "communityResults", "result", "ranked_community_timeline", "timeline",
      ],
    ]
    let url = try #require(
      Bundle.module.url(forResource: name, withExtension: "json", subdirectory: folder))
    let fixture = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
    #expect(fixture.at(["provenance"])?.stringValue == "redacted-capture")
    let result = try await TimelineResponseShape.urt.normalize(
      try #require(fixture.at(["payload"])),
      profile: try NormalizationProfile(
        name: "web-observed", version: 1, timelinePath: try #require(paths[folder]),
        indexUnit: .unicodeScalar),
      context: NormalizationContext(
        query: QueryIdentity(account: AccountID(userID: "synthetic-reader"), timeline: .home),
        direction: .refresh, responseRevision: "fixture-observed"))
    var listItems = 0
    for instruction in result.patch.instructions {
      guard case .add(let entries) = instruction else { continue }
      for entry in entries {
        let items: [TimelineItemContent]
        switch entry.content {
        case .item(let item): items = [item]
        case .module(let children): items = children.map(\.content)
        }
        listItems +=
          items.filter {
            if case .list = $0 { return true }
            return false
          }.count
      }
    }
    #expect(listItems >= lists)
    #expect(result.entities.posts.count >= posts)
    #expect(
      result.entities.posts.allSatisfy {
        if case .value = $0.author { return true }
        return false
      })
    #expect(!result.patch.cursors.isEmpty)
    let masked: Set<String> = [
      "image_url", "created_at_ms", "count", "richtext_types", "direction",
    ]
    #expect(
      result.issues.allSatisfy {
        profileFieldWasRedacted($0)
          || $0.reason == .unknownType || $0.path == ["card", "url"]
          || masked.contains($0.path.last ?? "")
      }, "Diagnostics: \(result.issues)")
    #expect(!result.issues.contains { [.missingIdentity, .invalidRoot].contains($0.reason) })
  }

  private func profileFieldWasRedacted(_ issue: DecodeIssue) -> Bool {
    issue.reason == .invalidItem
      && [
        ["banner", "image_url"], ["website", "url"], ["core", "created_at"],
      ].contains(issue.path)
  }

  private func post(_ id: String, text: String = "body", author: String = "author") -> JSONValue {
    .object([
      "__typename": .string("Tweet"), "rest_id": .string(id),
      "details": .object(["full_text": .string(text)]),
      "core": .object([
        "user_results": .object([
          "result": .object([
            "__typename": .string("User"), "rest_id": .string(author),
            "core": .object(["name": .string(author), "screen_name": .string(author)]),
          ])
        ])
      ]),
    ])
  }
  private func entry(_ id: String, post: JSONValue, sort: String = "90071992547409931234")
    -> JSONValue
  {
    .object([
      "entry_id": .string(id), "sort_index": .string(sort),
      "content": .object([
        "__typename": .string("TimelineTimelineItem"),
        "content": .object([
          "__typename": .string("TimelineTweet"), "tweet_results": .object(["result": post]),
        ]),
      ]),
    ])
  }
  private func response(_ entries: [JSONValue]) -> JSONValue {
    .object([
      "data": .object([
        "timeline_response": .object([
          "timeline": .object([
            "instructions": .array([
              .object(["__typename": .string("TimelineAddEntries"), "entries": .array(entries)])
            ])
          ])
        ])
      ])
    ])
  }
  private func normalize(_ value: JSONValue, maximumDepth: Int = 6) async throws -> NormalizedBatch
  {
    let query = QueryIdentity(account: AccountID(userID: "synthetic-reader"), timeline: .home)
    let profile = try NormalizationProfile(
      name: "fixture-native", version: 1, timelinePath: ["data", "timeline_response", "timeline"],
      indexUnit: .utf16, maximumDepth: maximumDepth)
    return try await TimelineNormalizer.normalize(
      value, profile: profile,
      context: NormalizationContext(
        query: query, direction: .refresh, responseRevision: "fixture-v1"))
  }

  @Test func test_MODEL_01_modernAuthorWinsAndExplicitNullDoesNotUseLegacy() async throws {
    var value = try #require(post("post-a", author: "new").objectValue)
    value["user"] = .object(["id_str": .string("old"), "name": .string("old")])
    let modern = try await normalize(response([entry("a", post: .object(value))]))
    #expect(modern.entities.posts.first?.author == .value(UserIdentity(userID: "new")))
    value.removeValue(forKey: "core")
    let legacy = try await normalize(response([entry("a", post: .object(value))]))
    #expect(legacy.entities.posts.first?.author == .value(UserIdentity(userID: "old")))
    value["core"] = .null
    let null = try await normalize(response([entry("a", post: .object(value))]))
    #expect(null.entities.posts.first?.author == .null)
  }

  @Test(arguments: [
    (14, 24, true, "@parent @root "), (8, 24, true, "@parent "),
    (0, 24, true, ""), (14, 24, false, nil),
    (10, 24, true, nil), (14, 99, true, nil), (14, 8, true, nil),
    (23, 24, true, nil),
  ])
  func replyPrefixUsesOnlyCompleteRecipientsBeforeTheDisplayRange(
    start: Int, end: Int, isReply: Bool, expected: String?
  ) async throws {
    let raw = "@parent @root @reader hi"
    var value = try #require(post("reply").objectValue)
    value.removeValue(forKey: "details")
    var legacy: [String: JSONValue] = [
      "full_text": .string(raw),
      "display_text_range": .array([.integer(Int64(start)), .integer(Int64(end))]),
    ]
    if isReply { legacy["in_reply_to_status_id_str"] = .string("parent") }
    value["legacy"] = .object(legacy)
    let result = try await normalize(response([entry("reply", post: .object(value))]))
    guard case .value(.plain(let document)) = result.entities.posts.first?.content else {
      Issue.record("Expected a plain post")
      return
    }
    #expect(document.rawText == raw)
    #expect(document.replyPrefix == expected)
  }

  @Test func test_MODEL_02_noteUsesItsOwnTextEntitiesAndRichText() async throws {
    var value = try #require(post("post-a", text: "short").objectValue)
    value["url_entities"] = .array([
      .object([
        "indices": .array([.integer(0), .integer(5)]), "url": .string("https://wrong.example"),
      ])
    ])
    value["note_tweet"] = .object([
      "note_tweet_results": .object([
        "result": .object([
          "__typename": .string("NoteTweet"), "text": .string("A longer @person note"),
          "entity_set": .object([
            "user_mentions": .array([
              .object([
                "indices": .array([.integer(9), .integer(16)]), "screen_name": .string("person"),
              ])
            ])
          ]),
          "richtext": .object([
            "richtext_tags": .array([
              .object([
                "from_index": .integer(0), "to_index": .integer(21),
                "richtext_types": .array([.string("Bold")]),
              ])
            ])
          ]),
        ])
      ])
    ])
    let result = try await normalize(response([entry("a", post: .object(value))]))
    guard case .value(.note(let document)) = result.entities.posts.first?.content else {
      Issue.record("Note not selected")
      return
    }
    #expect(document.rawText == "A longer @person note")
    #expect(document.entities.map(\.kind) == [.mention, .bold])
    #expect(!document.entities.contains { $0.rawURL == "https://wrong.example" })
  }

  @Test func test_MODEL_03_extendedMediaDoesNotReplaceMentions() async throws {
    var value = try #require(post("post-a", text: "@person").objectValue)
    let photos = (0..<4).map {
      JSONValue.object([
        "type": .string("photo"), "id_str": .string("m\($0)"),
        "media_url_https": .string("https://example.test/\($0).jpg"),
      ])
    }
    value["legacy"] = .object([
      "entities": .object([
        "media": .array([photos[0]]),
        "user_mentions": .array([
          .object([
            "indices": .array([.integer(0), .integer(7)]), "screen_name": .string("person"),
          ])
        ]),
      ]),
      "extended_entities": .object(["media": .array(photos)]),
    ])
    let result = try await normalize(response([entry("a", post: .object(value))]))
    guard let patch = result.entities.posts.first, case .value(let media) = patch.media,
      case .value(.plain(let text)) = patch.content
    else {
      Issue.record("Missing media")
      return
    }
    #expect(media.count == 4)
    #expect(text.entities.contains { $0.kind == .mention && $0.value == "person" })
  }

  @Test(arguments: [("list-web", 18), ("list-roost-2", 1)])
  func capturedRepostsKeepTheirOriginalAndActor(name: String, count: Int) async throws {
    let url = try #require(
      Bundle.module.url(
        forResource: name, withExtension: "json", subdirectory: "Fixtures/RWEB-003"))
    let fixture = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
    #expect(fixture.at(["provenance"]) == .string("redacted-capture"))
    let payload = try #require(fixture.at(["payload"]))
    func wrappers(_ value: JSONValue) -> [(String, String)] {
      if let object = value.objectValue {
        var found: [(String, String)] = []
        if let outer = value.at(["rest_id"])?.stringValue,
          let original = value.at(["legacy", "retweeted_status_result", "result", "rest_id"])?
            .stringValue
        {
          found.append((outer, original))
        }
        return found + object.values.flatMap(wrappers)
      }
      return value.arrayValue?.flatMap(wrappers) ?? []
    }
    let expected = wrappers(payload)
    #expect(expected.count == count)
    let result = try await TimelineResponseShape.urt.normalize(
      payload,
      profile: NormalizationProfile(
        name: "captured-reposts", version: 1,
        timelinePath: ["data", "list", "tweets_timeline", "timeline"], indexUnit: .unicodeScalar),
      context: NormalizationContext(
        query: QueryIdentity(account: AccountID(userID: "synthetic-reader"), timeline: .list),
        direction: .refresh, responseRevision: name))
    let entries = result.patch.instructions.flatMap { instruction -> [TimelineEntry] in
      if case .add(let entries) = instruction { return entries }
      return []
    }
    for (outerID, originalID) in expected {
      let outer = try #require(result.entities.posts.first { $0.id.postID == outerID })
      let original = try #require(result.entities.posts.first { $0.id.postID == originalID })
      #expect(outer.repost == .value(.present(original.id)))
      guard case .value(let actor) = outer.author, case .value = original.author,
        case .value = original.content
      else {
        Issue.record("Captured repost lost its actor, original author or body")
        continue
      }
      let entry = try #require(
        entries.first {
          if case .item(.post(let reference, _)) = $0.content {
            return reference.identity == outer.id
          }
          return false
        })
      guard case .item(.post(_, let context?)) = entry.content else {
        Issue.record("Captured outer event became an ordinary post")
        continue
      }
      #expect(context.outerPost == outer.id && context.actor == actor)
      #expect(context.original == .present(original.id))
      #expect(entry.occurrences.first?.post == original.id)
      #expect(entry.occurrences.first?.entry == entry.id)
    }
  }

  @Test func test_MODEL_04_repostsRetainOuterActorAndOriginalIdentity() async throws {
    var first = try #require(post("event-a", author: "actor-a").objectValue)
    var second = try #require(post("event-b", author: "actor-b").objectValue)
    let original = post("original", author: "creator")
    first["legacy"] = .object(["repostedStatusResults": .object(["result": original])])
    second["legacy"] = .object(["repostedStatusResults": .object(["result": original])])
    let result = try await normalize(
      response([entry("a", post: .object(first)), entry("b", post: .object(second))]))
    guard case .add(let entries) = result.patch.instructions.first else {
      Issue.record("Missing entries")
      return
    }
    let contexts = entries.compactMap { entry -> RepostContext? in
      if case .item(.post(_, let repost)) = entry.content { return repost }
      return nil
    }
    #expect(
      contexts.map(\.actor) == [UserIdentity(userID: "actor-a"), UserIdentity(userID: "actor-b")])
    #expect(contexts.allSatisfy { $0.original.identity == PostIdentity(postID: "original") })
    #expect(entries.map { $0.occurrences.first?.entry.entryID } == ["a", "b"])
  }

  @Test func test_MODEL_05_cyclesAndDepthBudgetsPreserveInput() async throws {
    let repeated = post("a")
    var middle = try #require(post("b").objectValue)
    middle["quotedPostResults"] = .object(["result": repeated])
    var outer = try #require(post("a").objectValue)
    outer["quotedPostResults"] = .object(["result": .object(middle)])
    let input = response([entry("entry", post: .object(outer))])
    let copy = input
    let result = try await normalize(input)
    #expect(input == copy)
    #expect(
      result.entities.posts.first { $0.id.postID == "b" }?.quote
        == .value(.limited(PostIdentity(postID: "a"), reason: .cycle)))
    let bounded = try await normalize(input, maximumDepth: 1)
    #expect(bounded.entities.posts.count == 1)
    #expect(bounded.issues.contains { $0.reason == .budgetExceeded })
  }

  @Test func nestedQuoteAliasKeepsEachIdentityAndTheExistingRecursionBudget() async throws {
    var middle = try #require(post("middle").objectValue)
    middle["nestedQuotedPostResults"] = .object(["result": post("leaf")])
    var outer = try #require(post("outer").objectValue)
    outer["quotedPostResults"] = .object(["result": .object(middle)])
    let input = response([entry("entry", post: .object(outer))])
    let original = input
    let result = try await normalize(input)
    #expect(input == original)
    #expect(Set(result.entities.posts.map(\.id.postID)) == ["outer", "middle", "leaf"])
    #expect(
      result.entities.posts.first { $0.id.postID == "middle" }?.quote
        == .value(.present(PostIdentity(postID: "leaf"))))
    let bounded = try await normalize(input, maximumDepth: 2)
    #expect(Set(bounded.entities.posts.map(\.id.postID)) == ["outer", "middle"])
    #expect(
      bounded.entities.posts.first { $0.id.postID == "middle" }?.quote
        == .value(.limited(PostIdentity(postID: "leaf"), reason: .depth)))
    middle["nestedQuotedPostResults"] = .object(["result": post("outer")])
    outer["quotedPostResults"] = .object(["result": .object(middle)])
    let cycle = try await normalize(response([entry("entry", post: .object(outer))]))
    #expect(
      cycle.entities.posts.first { $0.id.postID == "middle" }?.quote
        == .value(.limited(PostIdentity(postID: "outer"), reason: .cycle)))
  }

  @Test func test_MODEL_06_unavailableQuoteKeepsVisibleOuterPost() async throws {
    var outer = try #require(post("outer").objectValue)
    outer["quotedPostResults"] = .object([
      "rest_id": .string("hidden"),
      "result": .object([
        "__typename": .string("TweetUnavailable"), "message": .string("not visible"),
      ]),
    ])
    let result = try await normalize(response([entry("entry", post: .object(outer))]))
    #expect(result.entities.posts.first?.id == PostIdentity(postID: "outer"))
    #expect(
      result.entities.posts.first?.quote
        == .value(.unavailable(PostIdentity(postID: "hidden"), reason: "not visible")))
    #expect(
      result.entities.postViewers.contains {
        $0.post.postID == "hidden" && $0.account.userID == "synthetic-reader"
      })
  }

  @Test(arguments: ["quoted", "different", "[redacted]"])
  func declaredQuoteIdentityMustMatchEvenWhenTheOuterPostIsReadable(_ declared: String)
    async throws
  {
    var outer = try #require(post("outer", text: "Readable caption").objectValue)
    outer["legacy"] = .object(["quoted_status_id_str": .string(declared)])
    outer["quoted_status_result"] = .object(["result": post("quoted")])
    let result = try await normalize(response([entry("entry", post: .object(outer))]))
    let patch = try #require(result.entities.posts.first { $0.id.postID == "outer" })
    #expect(patch.content != .missing)
    let diagnostic = DecodeIssue(path: ["quoted_status_result", "rest_id"], reason: .invalidItem)
    if declared == "quoted" {
      #expect(patch.quote == .value(.present(PostIdentity(postID: "quoted"))))
      #expect(!result.issues.contains(diagnostic))
    } else {
      #expect(patch.quote == .value(.unavailable(PostIdentity(postID: declared), reason: nil)))
      #expect(result.issues.contains(diagnostic))
    }
  }

  @Test func test_MODEL_09_unknownMediaPreservesSafeMetadata() async throws {
    var value = try #require(post("a").objectValue)
    value["media_entities"] = .array([
      .object([
        "media_results": .object([
          "result": .object([
            "media_id": .string("m"),
            "media_info": .object([
              "__typename": .string("FutureMedia"),
              "original_img_url": .string("https://example.test/preview"),
              "alt_text": .string("description"),
            ]),
          ])
        ])
      ])
    ])
    let result = try await normalize(response([entry("a", post: .object(value))]))
    guard case .value(let media) = result.entities.posts.first?.media else {
      Issue.record("Missing media")
      return
    }
    #expect(media.first?.kind == .unknown("FutureMedia"))
    #expect(media.first?.alt == "description")
    #expect(media.first?.variants == [])
  }

  @Test func test_MODEL_10_aliasesHaveDeterministicPriorityAndDiagnostics() async throws {
    var raw = try #require(entry("preferred", post: post("a")).objectValue)
    raw["entryId"] = .string("conflict")
    raw["sortIndex"] = .string("other-sort")
    let result = try await normalize(response([.object(raw)]))
    guard case .add(let entries) = result.patch.instructions.first else {
      Issue.record("Missing entries")
      return
    }
    #expect(entries.first?.id.entryID == "preferred")
    #expect(entries.first?.sortIndex == "90071992547409931234")
    #expect(result.issues.contains { $0.reason == .aliasConflict })
    raw.removeValue(forKey: "entry_id")
    raw.removeValue(forKey: "sort_index")
    let alias = try await normalize(response([.object(raw)]))
    guard case .add(let aliasEntries) = alias.patch.instructions.first else { return }
    #expect(aliasEntries.first?.id.entryID == "conflict")
  }

  @Test func listItemsKeepOpaqueIdentityAndOnlyStatedDetails() async throws {
    func listEntry(_ id: String, list: [String: JSONValue]) -> JSONValue {
      .object([
        "entry_id": .string(id), "sort_index": .string("1"),
        "content": .object([
          "__typename": .string("TimelineTimelineItem"),
          "content": .object([
            "__typename": .string("TimelineTwitterList"), "list": .object(list),
          ]),
        ]),
      ])
    }
    let result = try await normalize(
      response([
        listEntry(
          "private",
          list: [
            "__typename": .string("List"), "rest_id": .string("90071992547409931234"),
            "name": .string("Reading"), "description": .string(""),
            "accessibility": .string("Private"), "member_count": .integer(12),
            "owner_results": .object([
              "result": .object(["core": .object(["screen_name": .string("reader")])])
            ]),
          ]),
        listEntry(
          "future",
          list: [
            "rest_id": .string("2"), "name": .string("Shared"),
            "accessibility": .string("FutureMode"),
          ]),
        listEntry("nameless", list: ["rest_id": .string("3")]),
      ]))
    guard case .add(let entries) = result.patch.instructions.first else {
      Issue.record("Missing entries")
      return
    }
    #expect(
      entries.first?.content
        == .item(
          .list(
            ListSummary(
              id: "90071992547409931234", name: "Reading", isPrivate: true, memberCount: 12,
              ownerUsername: "reader"))))
    #expect(entries[1].content == .item(.list(ListSummary(id: "2", name: "Shared"))))
    #expect(entries[2].content == .item(.unknown(rawType: "TimelineTwitterList", link: nil)))
    #expect(result.issues.contains { $0.reason == .unknownType && $0.path.last == "accessibility" })
    #expect(result.issues.contains { $0.reason == .missingIdentity })
  }

  @Test func pinnedTimelinesKeepServerOrderAndReplaceThePreviousSet() async throws {
    let query = QueryIdentity(account: AccountID(userID: "synthetic-reader"), timeline: .pinned)
    let profile = try NormalizationProfile(
      name: "pinned", version: 1, timelinePath: ["pinned_timelines"], indexUnit: .utf16)
    let pinned: JSONValue = .object([
      "pinned_timelines": .object([
        "__typename": .string("PinnedTimelines"),
        "pinned_timelines": .array([
          .object([
            "__typename": .string("CommunityPinnedTimeline"),
            "community_results": .object([
              "result": .object([
                "__typename": .string("Community"), "rest_id": .string("9"),
                "name": .string("Makers"), "member_count": .integer(1200),
                "role": .string("Member"),
              ])
            ]),
          ]),
          .object([
            "__typename": .string("ListPinnedTimeline"),
            "list": .object(["rest_id": .string("1"), "name": .string("Reading")]),
          ]),
          // Topics are supported now; a kind Roost does not know stays a diagnostic.
          .object(["__typename": .string("FuturePinnedTimeline"), "id": .string("t")]),
          .object(["__typename": .string("ListPinnedTimeline"), "list": .object([:])]),
          .object([
            "__typename": .string("ListPinnedTimeline"),
            "list": .object(["rest_id": .string("1"), "name": .string("Reading")]),
          ]),
        ]),
      ])
    ])
    let batch = try await TimelineResponseShape.pinnedTimelines.normalize(
      pinned, profile: profile,
      context: NormalizationContext(query: query, direction: .refresh, responseRevision: "r"))
    guard batch.patch.instructions.count == 2, batch.patch.instructions.first == .clear,
      case .add(let entries) = batch.patch.instructions.last
    else {
      Issue.record("Pinned timelines must replace the previous set")
      return
    }
    #expect(entries.map(\.id.entryID) == ["community-9", "list-1"])
    #expect(
      entries.first?.content
        == .item(
          .community(CommunitySummary(id: "9", name: "Makers", memberCount: 1200, role: "Member"))
        ))
    #expect(batch.issues.contains { $0.reason == .unknownType })
    #expect(batch.issues.contains { $0.reason == .missingIdentity })
    #expect(batch.issues.contains { $0.reason == .aliasConflict })
    await #expect(throws: NormalizationError.self) {
      try await TimelineResponseShape.pinnedTimelines.normalize(
        .object([:]), profile: profile,
        context: NormalizationContext(query: query, direction: .refresh, responseRevision: "r"))
    }
  }

  @Test func singlePostDetailsReplaceLocalProjectionsAndRejectOtherPosts() async throws {
    let profile = try NormalizationProfile(
      name: "detail", version: 1, timelinePath: ["tweet_result_by_rest_id"], indexUnit: .utf16)
    func detail(_ owner: String, _ value: JSONValue) async throws -> NormalizedBatch {
      let query = QueryIdentity(
        account: AccountID(userID: "synthetic-reader"), timeline: .post, owner: owner)
      return try await TimelineResponseShape.singlePost.normalize(
        .object(["tweet_result_by_rest_id": .object(["result": value])]), profile: profile,
        context: NormalizationContext(query: query, direction: .refresh, responseRevision: "r"))
    }
    let batch = try await detail("wanted", post("wanted"))
    guard batch.patch.instructions.first == .clear,
      case .add(let entries) = batch.patch.instructions.last
    else {
      Issue.record("A detail must replace the local projection")
      return
    }
    #expect(entries.map(\.id.entryID) == ["post-wanted"])
    #expect(batch.entities.posts.map(\.id.postID) == ["wanted"])
    await #expect(throws: NormalizationError.unexpectedIdentity) {
      try await detail("wanted", post("someone-else"))
    }
    let tombstone = try await detail(
      "gone", .object(["__typename": .string("TweetTombstone")]))
    guard case .add(let gone) = tombstone.patch.instructions.last else { return }
    #expect(gone.first?.id.entryID == "post-gone")
    await #expect(throws: NormalizationError.self) {
      try await TimelineResponseShape.singlePost.normalize(
        .object([:]), profile: profile,
        context: NormalizationContext(
          query: QueryIdentity(account: AccountID(userID: "r"), timeline: .post, owner: "x"),
          direction: .refresh, responseRevision: "r"))
    }
  }

  @Test(arguments: ["before-web", "pending-web"])
  func capturedApprovalCommunityHeadersKeepServerRequestState(name: String) async throws {
    let url = try #require(
      Bundle.module.url(
        forResource: name, withExtension: "json", subdirectory: "Fixtures/CommunityApproval"))
    let fixture = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
    #expect(fixture.at(["provenance"])?.stringValue == "redacted-capture")
    let response = try #require(fixture.at(["payload"]))
    let id = try #require(
      response.at(["data", "communityResults", "result", "id_str"])?.stringValue)
    let query = QueryIdentity(
      account: AccountID(userID: "reader"), timeline: .community, owner: id)
    let profile = try NormalizationProfile(
      name: "approval-header", version: 1, timelinePath: ["data", "communityResults", "result"],
      indexUnit: .utf16)
    let batch = try await TimelineResponseShape.communityHeader.normalize(
      response, profile: profile,
      context: NormalizationContext(query: query, direction: .refresh, responseRevision: name))
    guard batch.patch.instructions.count == 1,
      case .pin(let entry) = batch.patch.instructions.first,
      case .item(.community(let community)) = entry.content
    else {
      Issue.record("Missing captured community")
      return
    }
    #expect(entry.id.entryID == CommunityHeaderNormalizer.headerEntryID)
    #expect(entry.id.query == query)
    #expect(community.id == id && community.role == "NonMember")
    #expect(
      community.membershipStatus == (name == "before-web" ? .requestRequired : .requestPending))
    #expect(community.question != nil)
  }

  @Test(arguments: ["ViewerRequestRequired", "ViewerRequestPending", "UnknownReason", ""])
  func communityApprovalUsesObservedJoinActionEvidence(reason: String) async throws {
    let query = QueryIdentity(
      account: AccountID(userID: "reader"), timeline: .communities, owner: "reader")
    let profile = try NormalizationProfile(
      name: "approval", version: 1, timelinePath: ["slice"], indexUnit: .utf16)
    var raw: [String: JSONValue] = [
      "id_str": .string("6"), "name": .string("Feedback"), "role": .string("NonMember"),
      "join_policy": .string("RestrictedJoinRequestsRequireModeratorApproval"),
      "question": .string("Why would you like to join?"),
      "viewer_relationship": .object([
        "moderation_state": .object(["__typename": .string("CommunityUserDefaultModerationState")])
      ]),
    ]
    if !reason.isEmpty {
      raw["actions"] = .object([
        "join_action_result": .object([
          "__typename": .string("CommunityJoinActionUnavailable"), "reason": .string(reason),
        ])
      ])
    }
    let response: JSONValue = .object([
      "slice": .object(["items_results": .array([.object(["result": .object(raw)])])])
    ])
    let batch = try await TimelineResponseShape.communityMemberships.normalize(
      response, profile: profile,
      context: NormalizationContext(query: query, direction: .refresh, responseRevision: "approval")
    )
    guard case .add(let entries) = batch.patch.instructions.last,
      case .item(.community(let community)) = entries.first?.content
    else {
      Issue.record("Missing community")
      return
    }
    #expect(community.question == "Why would you like to join?")
    #expect(community.joinActionReason == (reason.isEmpty ? nil : reason))
    let expected: CommunityMembershipStatus? =
      switch reason {
      case "ViewerRequestRequired": .requestRequired
      case "ViewerRequestPending": .requestPending
      default: nil
      }
    #expect(community.membershipStatus == expected)
    #expect(
      try JSONDecoder().decode(CommunitySummary.self, from: JSONEncoder().encode(community))
        == community)
  }

  @Test func olderCommunityCacheAndUnknownJoinActionDoNotInventApprovalState() throws {
    let old = Data(
      #"{"id":"6","name":"Feedback","role":"NonMember","joinPolicy":"RestrictedJoinRequestsRequireModeratorApproval"}"#
        .utf8)
    let cached = try JSONDecoder().decode(CommunitySummary.self, from: old)
    #expect(
      cached.joinActionReason == nil && cached.question == nil && cached.membershipStatus == nil)
    let unfamiliar = CommunitySummary(
      id: "6", name: "Feedback", role: "NonMember",
      joinPolicy: "RestrictedJoinRequestsRequireModeratorApproval",
      joinActionType: "UnknownAction", joinActionReason: "ViewerRequestPending")
    #expect(unfamiliar.membershipStatus == nil)
    let open = CommunitySummary(id: "7", name: "Open", role: "NonMember", joinPolicy: "Open")
    #expect(open.membershipStatus == .nonMember)
    #expect(CommunitySummary(id: "7", name: "Open", role: "Member").membershipStatus == .member)
    #expect(CommunitySummary(id: "7", name: "Open", role: "Admin").membershipStatus == nil)
  }

  /// A community keeps its own banner for its row and page; X's preset default and anything
  /// that is not a web address are not kept.
  @Test func communityKeepsItsOwnBannerOnly() async throws {
    let query = QueryIdentity(
      account: AccountID(userID: "reader"), timeline: .communities, owner: "reader")
    let profile = try NormalizationProfile(
      name: "banner", version: 1, timelinePath: ["slice"], indexUnit: .utf16)
    func banner(_ url: String) -> JSONValue {
      .object(["media_info": .object(["original_img_url": .string(url)])])
    }
    let preset = banner("https://pbs.twimg.com/community_banner_img/default.jpg")
    let response: JSONValue = .object([
      "slice": .object([
        "items_results": .array([
          .object([
            "result": .object([
              "id_str": .string("1"), "name": .string("Own"),
              "custom_banner_media": banner("https://pbs.twimg.com/community_banner_img/1.jpg"),
              "default_banner_media": preset,
            ])
          ]),
          .object([
            "result": .object([
              "id_str": .string("2"), "name": .string("Preset"), "default_banner_media": preset,
            ])
          ]),
          .object([
            "result": .object([
              "id_str": .string("3"), "name": .string("Script"),
              "custom_banner_media": banner("javascript:alert(1)"),
            ])
          ]),
        ])
      ])
    ])
    let batch = try await TimelineResponseShape.communityMemberships.normalize(
      response, profile: profile,
      context: NormalizationContext(query: query, direction: .refresh, responseRevision: "b"))
    guard case .add(let entries) = batch.patch.instructions.last else {
      Issue.record("Missing communities")
      return
    }
    let banners = entries.map { entry -> URL? in
      guard case .item(.community(let community)) = entry.content else { return nil }
      return community.banner
    }
    #expect(
      banners == [URL(string: "https://pbs.twimg.com/community_banner_img/1.jpg"), nil, nil])
    // A community cached before banners were read still decodes, without one.
    let cached = try JSONDecoder().decode(
      CommunitySummary.self, from: Data(#"{"id":"6","name":"Feedback"}"#.utf8))
    #expect(cached.banner == nil)
  }

  @Test func joinedCommunitiesReplaceTheSetWithoutInventingAnotherPage() async throws {
    let query = QueryIdentity(
      account: AccountID(userID: "synthetic-reader"), timeline: .communities,
      owner: "synthetic-reader")
    let profile = try NormalizationProfile(
      name: "communities", version: 1,
      timelinePath: ["user_result_by_rest_id", "result", "community_memberships_slice"],
      indexUnit: .utf16)
    let community = { (id: String, name: String) -> JSONValue in
      .object([
        "result": .object([
          "__typename": .string("Community"), "rest_id": .string(id), "name": .string(name),
        ])
      ])
    }
    let response: JSONValue = .object([
      "user_result_by_rest_id": .object([
        "result": .object([
          "community_memberships_slice": .object([
            "items_results": .array([
              community("9", "Makers"), .object(["result": .object([:])]), community("9", "Makers"),
              community("4", "Readers"),
            ])
          ])
        ])
      ])
    ])
    let batch = try await TimelineResponseShape.communityMemberships.normalize(
      response, profile: profile,
      context: NormalizationContext(query: query, direction: .refresh, responseRevision: "r"))
    guard batch.patch.instructions.first == .clear,
      case .add(let entries) = batch.patch.instructions.last
    else {
      Issue.record("A membership page must replace the set")
      return
    }
    #expect(entries.map(\.id.entryID) == ["community-9", "community-4"])
    #expect(batch.patch.cursors.isEmpty)
    #expect(batch.issues.map(\.reason).contains(.missingIdentity))
    #expect(batch.issues.map(\.reason).contains(.aliasConflict))
  }

  @Test func test_MEDIA_06_mediaWithoutIDsKeepAStablePositionIdentity() async throws {
    var value = try #require(post("with-media").objectValue)
    let image: JSONValue = .object([
      "media_results": .object([
        "result": .object([
          "media_info": .object([
            "__typename": .string("ApiImage"),
            "original_img_url": .string("https://pbs.twimg.com/media/synthetic.jpg"),
          ])
        ])
      ])
    ])
    var identified = try #require(image.objectValue)
    identified["media_results"] = .object([
      "result": .object([
        "media_id": .string("remote-7"),
        "media_info": .object(["__typename": .string("ApiImage")]),
      ])
    ])
    value["media_entities"] = .array([image, .object(identified), image])
    let raw = response([entry("with-media", post: .object(value))])
    let first = try await normalize(raw)
    let second = try await normalize(raw)
    guard case .value(let media) = first.entities.posts.first?.media,
      case .value(let again) = second.entities.posts.first?.media
    else {
      Issue.record("Missing media")
      return
    }
    let post = PostIdentity(postID: "with-media")
    #expect(
      media.map(\.id) == [
        .temporary(post: post, position: 0), .remote("remote-7"),
        .temporary(post: post, position: 2),
      ])
    #expect(again.map(\.id) == media.map(\.id))
    #expect(Set(media.map(\.id)).count == 3)
  }

  @Test func test_MODEL_11_onlyExplicitQualityFilterValuesCountAsReadings() throws {
    let field = "universal_quality_filtering_enabled"
    #expect(try QualityFilterSetting.parse(.object([field: .string("enabled")])))
    #expect(try !QualityFilterSetting.parse(.object([field: .string("disabled")])))
    #expect(throws: SettingsReadError.missingValue) { try QualityFilterSetting.parse(.object([:])) }
    // The snapshot's name for the field is not what the read returns.
    #expect(throws: SettingsReadError.missingValue) {
      try QualityFilterSetting.parse(.object(["universal_quality_filtering": .string("enabled")]))
    }
    for raw: JSONValue in [.null, .bool(false), .string("off"), .string("")] {
      #expect(throws: SettingsReadError.unrecognizedValue) {
        try QualityFilterSetting.parse(.object([field: raw]))
      }
    }
    #expect(QualityFilterSetting.formValue(false) == "disabled")
  }

  /// The web read and two independent Roost reads with transaction IDs, all redacted.
  /// These captures observed the filter enabled; disabled and missing values are covered above.
  @Test func capturedSettingsReadsCarryTheQualityFilter() throws {
    for name in ["settings-web", "settings-roost-1", "settings-roost-2"] {
      let url = try #require(
        Bundle.module.url(
          forResource: name, withExtension: "json", subdirectory: "Fixtures/X-REST-01"))
      let fixture = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
      #expect(fixture.at(["provenance"])?.stringValue == "redacted-capture")
      #expect(fixture.at(["contractID"])?.stringValue == "X-REST-01")
      let payload = try #require(fixture.at(["payload"]))
      #expect(try QualityFilterSetting.parse(payload))
      #expect(payload.at(["screen_name"])?.stringValue == "[redacted]")
    }
  }

  @Test func malformedRootsFailButIndividualEntriesAreIsolated() async throws {
    await #expect(throws: NormalizationError.self) { try await normalize(.object([:])) }
    let result = try await normalize(
      response([.string("broken"), entry("valid", post: post("valid"))]))
    guard case .add(let entries) = result.patch.instructions.first else {
      Issue.record("No entries")
      return
    }
    #expect(entries.count == 1)
    #expect(result.issues.contains { $0.reason == .missingIdentity })
  }

  @Test func mediaListFixturesFlattenModulesAndContinuationsInOrder() async throws {
    let account = AccountID(userID: "SYNTHETIC")
    let searchPath = ["data", "search_by_raw_query", "search_timeline", "timeline"]
    let profilePath = ["data", "user", "result", "timeline", "timeline"]
    let communityPath = [
      "data", "communityResults", "result", "community_media_timeline", "timeline",
    ]

    func loadPayload(_ dir: String, _ name: String) throws -> JSONValue {
      let url = try #require(
        Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures/\(dir)")
      )
      let fixture = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
      return try #require(fixture.at(["payload"]))
    }

    func rawModuleInfo(
      in payload: JSONValue, path: [String]
    ) throws -> (moduleID: String, sortIndex: String?, itemIDs: [String]) {
      let insts = try #require(payload.at(path + ["instructions"])?.arrayValue)
      for ins in insts {
        let kind = ins.at(["type"])?.stringValue ?? ins.at(["__typename"])?.stringValue
        if kind == "TimelineAddEntries" {
          for raw in ins.at(["entries"])?.arrayValue ?? [] {
            let content = raw.at(["content"])
            let ct =
              content?.at(["__typename"])?.stringValue ?? content?.at(["entryType"])?.stringValue
            if ct == "TimelineTimelineModule" {
              let id = try #require(raw.at(["entryId"])?.stringValue)
              let sort = raw.at(["sortIndex"])?.stringValue
              let items = (content?.at(["items"])?.arrayValue ?? []).compactMap {
                $0.at(["entryId"])?.stringValue
              }
              return (id, sort, items)
            }
          }
        } else if kind == "TimelineAddToModule" {
          let id = try #require(ins.at(["moduleEntryId"])?.stringValue)
          let items = (ins.at(["moduleItems"])?.arrayValue ?? []).compactMap {
            $0.at(["entryId"])?.stringValue
          }
          return (id, nil, items)
        }
      }
      throw NormalizationError.malformedInstructions
    }

    func nonCursorEntries(in instructions: [TimelineInstruction]) -> [TimelineEntry] {
      instructions.flatMap { inst -> [TimelineEntry] in
        guard case .add(let items) = inst else { return [] }
        return items.filter {
          if case .item(.cursor) = $0.content { return false }
          return true
        }
      }
    }

    let cases:
      [(String, String, [String], QueryIdentity, TimelineResponseShape, LoadDirection, Int)] = [
        (
          "XGQL-398", "search-videos-roost", searchPath,
          QueryIdentity(account: account, timeline: .search, child: "video", filter: "q"),
          .urt, .refresh, 48
        ),
        (
          "XGQL-398", "search-videos-older-roost", searchPath,
          QueryIdentity(account: account, timeline: .search, child: "video", filter: "q"),
          .urt, .append, 47
        ),
        (
          "XGQL-398", "search-photos-roost", searchPath,
          QueryIdentity(account: account, timeline: .search, child: "image", filter: "q"),
          .urt, .refresh, 48
        ),
        (
          "XGQL-398", "search-photos-web", searchPath,
          QueryIdentity(account: account, timeline: .search, child: "image", filter: "q"),
          .urt, .refresh, 48
        ),
        (
          "XGQL-398", "search-photos-older-roost", searchPath,
          QueryIdentity(account: account, timeline: .search, child: "image", filter: "q"),
          .urt, .append, 46
        ),
        (
          "RWEB-023", "profile-public-web", profilePath,
          QueryIdentity(
            account: account, timeline: .user, owner: "u1", child: "media", filter: "photos"),
          .urt, .refresh, 17
        ),
        (
          "RWEB-023", "profile-public-older-web", profilePath,
          QueryIdentity(
            account: account, timeline: .user, owner: "u1", child: "media", filter: "photos"),
          .urt, .append, 12
        ),
        (
          "RWEB-052", "media-first-web", communityPath,
          QueryIdentity(account: account, timeline: .communityMedia, owner: "c1"),
          .scopedDirectory, .refresh, 30
        ),
        (
          "RWEB-052", "media-next-web", communityPath,
          QueryIdentity(account: account, timeline: .communityMedia, owner: "c1"),
          .scopedDirectory, .append, 30
        ),
      ]

    var saved: [String: (NormalizedBatch, [String])] = [:]
    for (dir, name, path, query, shape, direction, expectedCount) in cases {
      let payload = try loadPayload(dir, name)
      let raw = try rawModuleInfo(in: payload, path: path)
      #expect(raw.itemIDs.count == expectedCount)
      let batch = try await shape.normalize(
        payload,
        profile: try NormalizationProfile(
          name: name, version: 1, timelinePath: path, indexUnit: .unicodeScalar),
        context: NormalizationContext(query: query, direction: direction, responseRevision: name))
      let flat = nonCursorEntries(in: batch.patch.instructions)
      #expect(flat.count == expectedCount)
      #expect(flat.map(\.id.entryID) == raw.itemIDs)
      #expect(flat.allSatisfy { if case .item = $0.content { true } else { false } })
      #expect(batch.patch.instructions.contains(.remove([raw.moduleID])))
      #expect(
        !batch.patch.instructions.contains {
          if case .addToModule = $0 { true } else { false }
        })
      if let sort = raw.sortIndex {
        #expect(flat.allSatisfy { $0.sortIndex == sort })
      }
      saved[name] = (batch, raw.itemIDs)
    }

    // Sequential refresh -> append preserves exact order without modules for profile & community.
    for (first, next) in [
      ("profile-public-web", "profile-public-older-web"),
      ("media-first-web", "media-next-web"),
    ] {
      let (firstBatch, firstIDs) = try #require(saved[first])
      let (nextBatch, nextIDs) = try #require(saved[next])
      let query = firstBatch.patch.query
      let afterFirst = try TimelineReducer.apply(firstBatch.patch, to: TimelineState(query: query))
      let afterNext = try TimelineReducer.apply(nextBatch.patch, to: afterFirst)
      #expect(afterNext.entries.map(\.id.entryID) == firstIDs + nextIDs)
    }

    // Prepend continuation puts incoming items at the top in order.
    let videoQuery = QueryIdentity(account: account, timeline: .search, child: "video", filter: "q")
    let prependPayload: JSONValue = .object([
      "instructions": .array([
        .object([
          "type": .string("TimelineAddToModule"),
          "moduleEntryId": .string("mod-1"),
          "prepend": .bool(true),
          "moduleItems": .array([
            .object([
              "entryId": .string("new-1"),
              "item": .object([
                "itemContent": .object([
                  "__typename": .string("TimelineTweet"),
                  "tweet_results": .object(["result": post("p-new-1")]),
                ])
              ]),
            ]),
            .object([
              "entryId": .string("new-2"),
              "item": .object([
                "itemContent": .object([
                  "__typename": .string("TimelineTweet"),
                  "tweet_results": .object(["result": post("p-new-2")]),
                ])
              ]),
            ]),
          ]),
        ])
      ])
    ])
    let prependBatch = try await TimelineNormalizer.normalize(
      prependPayload,
      profile: try NormalizationProfile(
        name: "p", version: 1, timelinePath: [], indexUnit: .unicodeScalar),
      context: NormalizationContext(query: videoQuery, direction: .prepend, responseRevision: "p"))
    var base = TimelineState(query: videoQuery)
    base.entries = [
      TimelineEntry(
        id: EntryIdentity(query: videoQuery, entryID: "old-1"), sortIndex: "1",
        content: .item(.label("old")))
    ]
    let afterPrepend = try TimelineReducer.apply(prependBatch.patch, to: base)
    #expect(afterPrepend.entries.map(\.id.entryID) == ["new-1", "new-2", "old-1"])
  }

  @Test func nonMediaAndRecommendationModulesRemainUnflattened() async throws {
    let account = AccountID(userID: "SYNTHETIC")
    let replyURL = try #require(
      Bundle.module.url(
        forResource: "reply-recent-first", withExtension: "json", subdirectory: "Fixtures/XGQL-440")
    )
    let replyFixture = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: replyURL))
    let replyQuery = QueryIdentity(
      account: account, timeline: .post, owner: "SYNTHETIC", sort: "recent")
    let replyBatch = try await TimelineNormalizer.normalize(
      try #require(replyFixture.at(["payload"])),
      profile: try NormalizationProfile(
        name: "reply", version: 1,
        timelinePath: ["data", "threaded_conversation_with_injections_v2"],
        indexUnit: .unicodeScalar),
      context: NormalizationContext(query: replyQuery, direction: .refresh, responseRevision: "r"))
    let replyModules = replyBatch.patch.instructions.flatMap { inst -> [TimelineEntry] in
      guard case .add(let items) = inst else { return [] }
      return items.filter { if case .module = $0.content { true } else { false } }
    }
    #expect(!replyModules.isEmpty)

    func moduleResponse(whoToFollow: Bool) -> JSONValue {
      var content: [String: JSONValue] = [
        "__typename": .string("TimelineTimelineModule"),
        "items": .array([
          .object([
            "entryId": .string("child-1"),
            "item": .object([
              "itemContent": .object([
                "__typename": .string("TimelineTweet"),
                "tweet_results": .object(["result": post("p-1")]),
              ])
            ]),
          ])
        ]),
      ]
      if whoToFollow {
        content["clientEventInfo"] = .object([
          "component": .string("suggest_who_to_follow"),
          "details": .object([
            "timelinesDetails": .object(["injectionType": .string("WhoToFollow")])
          ]),
        ])
      }
      return .object([
        "instructions": .array([
          .object([
            "type": .string("TimelineAddEntries"),
            "entries": .array([
              .object([
                "entryId": .string("mod-1"),
                "sortIndex": .string("100"),
                "content": .object(content),
              ])
            ]),
          ])
        ])
      ])
    }

    let profile = try NormalizationProfile(
      name: "m", version: 1, timelinePath: [], indexUnit: .unicodeScalar)
    let keptQueries = [
      QueryIdentity(account: account, timeline: .home, sort: "ranked"),
      QueryIdentity(account: account, timeline: .search, child: nil, filter: "q"),
      QueryIdentity(account: account, timeline: .search, child: "live", filter: "q"),
      QueryIdentity(account: account, timeline: .user, owner: "u1"),
      QueryIdentity(account: account, timeline: .user, owner: "u1", child: "replies"),
      QueryIdentity(account: account, timeline: .explore),
    ]
    for query in keptQueries {
      let batch = try await TimelineNormalizer.normalize(
        moduleResponse(whoToFollow: false), profile: profile,
        context: NormalizationContext(query: query, direction: .refresh, responseRevision: "m"))
      let entries = batch.patch.instructions.flatMap { inst -> [TimelineEntry] in
        if case .add(let items) = inst { return items }
        return []
      }
      #expect(entries.count == 1)
      #expect({ if case .module = entries[0].content { true } else { false } }())
    }

    let wtfBatch = try await TimelineNormalizer.normalize(
      moduleResponse(whoToFollow: true), profile: profile,
      context: NormalizationContext(
        query: QueryIdentity(account: account, timeline: .search, child: "video", filter: "q"),
        direction: .refresh, responseRevision: "wtf"))
    let wtfEntries = wtfBatch.patch.instructions.flatMap { inst -> [TimelineEntry] in
      if case .add(let items) = inst { return items }
      return []
    }
    #expect(wtfEntries.count == 1)
    #expect(wtfEntries[0].purpose == .followRecommendation)
  }

  @Test func legacyCachedMediaModuleReplaysFlatAndAvoidsDuplicatesOnRefreshAndAppend() async throws
  {
    let owner = AccountRef(id: AccountID(userID: "SYNTHETIC"), sessionGeneration: 1)
    let query = QueryIdentity(
      account: owner.id, timeline: .user, owner: "u1", child: "media", filter: "photos")
    let legacyModule = TimelineEntry(
      id: EntryIdentity(query: query, entryID: "grid-mod"),
      sortIndex: "500",
      content: .module([
        TimelineModuleItem(
          id: "c1", content: .post(.present(PostIdentity(postID: "p1")), repost: nil)),
        TimelineModuleItem(
          id: "c2", content: .post(.present(PostIdentity(postID: "p2")), repost: nil)),
      ]))
    let seedStore = TimelineStore()
    let seedBinding = try await seedStore.bind(slotID: UUID(), query: query, account: owner)
    let seedTicket = try await seedStore.begin(.refresh, binding: seedBinding)
    let seedBatch = NormalizedBatch(
      entities: EntityDelta(),
      patch: TimelinePatch(
        query: query, direction: .refresh, instructions: [.clear, .add([legacyModule])],
        cursors: [.bottom: .value(TimelineCursor(token: "cur-1"))]),
      issues: [])
    try await seedStore.commit(
      seedBatch, ticket: seedTicket,
      lease: RequestLease(
        credential: CredentialRef(account: owner, audience: .xWeb, mode: .cookie, revision: 1),
        queryGeneration: seedTicket.generation))
    try await seedStore.setViewport(
      ViewportAnchor(entryID: "grid-mod", offset: 40), binding: seedBinding)
    let archive = try await seedStore.archive(seedBinding)
    let legacyState = try await seedStore.snapshot(seedBinding).state

    let store = TimelineStore()
    let binding = try await store.bind(slotID: UUID(), query: query, account: owner)
    let replayTicket = try await store.beginReplay(binding)
    try await store.replay(archive, ticket: replayTicket)
    let replayed = try await store.snapshot(binding)
    #expect(replayed.state.entries.map(\.id.entryID) == ["c1", "c2"])
    #expect(replayed.state.viewport == ViewportAnchor(entryID: "c1", offset: 0))

    // Append with overlapping c2 and new c3 via TimelineAddToModule preserves c1 and avoids dupes.
    let profile = try NormalizationProfile(
      name: "c", version: 1, timelinePath: [], indexUnit: .unicodeScalar)
    let appendPayload: JSONValue = .object([
      "instructions": .array([
        .object([
          "type": .string("TimelineAddToModule"),
          "moduleEntryId": .string("grid-mod"),
          "moduleItems": .array([
            .object([
              "entryId": .string("c2"),
              "item": .object([
                "itemContent": .object([
                  "__typename": .string("TimelineTweet"),
                  "tweet_results": .object(["result": post("p2")]),
                ])
              ]),
            ]),
            .object([
              "entryId": .string("c3"),
              "item": .object([
                "itemContent": .object([
                  "__typename": .string("TimelineTweet"),
                  "tweet_results": .object(["result": post("p3")]),
                ])
              ]),
            ]),
          ]),
        ])
      ])
    ])
    let appendBatch = try await TimelineNormalizer.normalize(
      appendPayload, profile: profile,
      context: NormalizationContext(query: query, direction: .append, responseRevision: "a"))
    let appendTicket = try await store.begin(.append, binding: binding)
    let lease = RequestLease(
      credential: CredentialRef(account: owner, audience: .xWeb, mode: .cookie, revision: 1),
      queryGeneration: appendTicket.generation)
    try await store.commit(appendBatch, ticket: appendTicket, lease: lease)
    let appended = try await store.snapshot(binding)
    #expect(appended.state.entries.map(\.id.entryID) == ["c1", "c2", "c3"])

    // Refresh without TimelineClearCache directly against legacy module removes it without dupes.
    let refreshPayload: JSONValue = .object([
      "instructions": .array([
        .object([
          "type": .string("TimelineAddEntries"),
          "entries": .array([
            .object([
              "entryId": .string("grid-mod"),
              "sortIndex": .string("501"),
              "content": .object([
                "__typename": .string("TimelineTimelineModule"),
                "items": .array([
                  .object([
                    "entryId": .string("c0"),
                    "item": .object([
                      "itemContent": .object([
                        "__typename": .string("TimelineTweet"),
                        "tweet_results": .object(["result": post("p0")]),
                      ])
                    ]),
                  ]),
                  .object([
                    "entryId": .string("c1"),
                    "item": .object([
                      "itemContent": .object([
                        "__typename": .string("TimelineTweet"),
                        "tweet_results": .object(["result": post("p1")]),
                      ])
                    ]),
                  ]),
                ]),
              ]),
            ])
          ]),
        ])
      ])
    ])
    let refreshBatch = try await TimelineNormalizer.normalize(
      refreshPayload, profile: profile,
      context: NormalizationContext(query: query, direction: .refresh, responseRevision: "r"))
    let refreshed = try TimelineReducer.apply(refreshBatch.patch, to: legacyState)
    #expect(refreshed.entries.map(\.id.entryID) == ["c0", "c1"])
  }

  @Test func bioShortLinksArePutBackAsTheAddressesXExpandedThemTo() async throws {
    var value = try #require(post("post-bio").objectValue)
    let short = "https://t.co/SYNTH1"
    value["core"] = .object([
      "user_results": .object([
        "result": .object([
          "__typename": .string("User"), "rest_id": .string("bio-author"),
          "core": .object(["name": .string("Bio"), "screen_name": .string("bio")]),
          "profile_bio": .object([
            "description": .string("Read \(short) and \(short)9 and https://t.co/UNSAFE"),
            "entities": .object([
              "description": .object([
                "urls": .array([
                  .object([
                    "url": .string(short), "expanded_url": .string("https://example.com/roost"),
                    "display_url": .string("example.com/roost"),
                  ]),
                  .object([
                    "url": .string("https://t.co/UNSAFE"),
                    "expanded_url": .string("javascript:alert(1)"),
                  ]),
                ])
              ])
            ]),
          ]),
        ])
      ])
    ])
    let result = try await normalize(response([entry("a", post: .object(value))]))
    let user = try #require(
      result.entities.users.first { $0.id == UserIdentity(userID: "bio-author") })
    // Only the listed link, whole, and only to a safe web address.
    #expect(
      user.bio == .value("Read https://example.com/roost and \(short)9 and https://t.co/UNSAFE"))
  }
}
