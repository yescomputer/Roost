import Foundation
import RoostDomain
import RoostIdentity
import Testing

@testable import RoostProtocol

struct ThreadPostDetailTests {
  @Test func capturedIndependentNativeDetailsPreserveOneAuthorAndTheRootReplyConversation()
    throws
  {
    let url = try #require(
      Bundle.module.url(
        forResource: "native-two-part", withExtension: "json", subdirectory: "Fixtures/Threads"))
    let fixture = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
    #expect(fixture.at(["provenance"])?.stringValue == "redacted-capture")
    let posts = try #require(fixture.at(["payload", "identity", "tweet_id"])?.arrayValue)
    try #require(posts.count == 2)
    let rootID = try #require(posts[0].stringValue)
    let replyID = try #require(posts[1].stringValue)
    let author = try #require(fixture.at(["payload", "identity", "user_id"])?.stringValue)
    let root = try ThreadPostDetail.decode(
      try #require(fixture.at(["payload", "root", "data"])),
      timelinePath: ["threaded_conversation_with_injections_v2"],
      post: PostIdentity(postID: rootID))
    let reply = try ThreadPostDetail.decode(
      try #require(fixture.at(["payload", "reply", "data"])),
      timelinePath: ["threaded_conversation_with_injections_v2"],
      post: PostIdentity(postID: replyID))
    #expect(root.post != reply.post && root.author.userID == author)
    #expect(root.parent == nil && root.replyAuthor == nil && root.conversation == root.post)
    #expect(reply.author == root.author && reply.replyAuthor == root.author)
    #expect(reply.parent == root.post && reply.conversation == root.post)
    #expect(root.mediaIDs.isEmpty && reply.mediaIDs.isEmpty)
  }

  private func tweet(_ id: String = "synthetic-post") -> JSONValue {
    .object([
      "__typename": .string("Tweet"), "rest_id": .string(id),
      "core": .object([
        "user_results": .object(["result": .object(["rest_id": .string("synthetic-owner")])])
      ]),
      "legacy": .object([
        "id_str": .string(id), "user_id_str": .string("synthetic-owner"),
        "full_text": .string("合成 🐦"), "conversation_id_str": .string(id),
        "entities": .object(["urls": .array([]), "media": .array([])]),
      ]),
    ])
  }
  private func response(_ tweet: JSONValue, module: Bool = false) -> JSONValue {
    let item: JSONValue = .object([
      "itemContent": .object(["tweet_results": .object(["result": tweet])])
    ])
    let content: JSONValue = module ? .object(["items": .array([.object(["item": item])])]) : item
    return .object([
      "threaded_conversation_with_injections_v2": .object([
        "instructions": .array([
          .object([
            "type": .string("TimelineAddEntries"),
            "entries": .array([.object(["content": content])]),
          ])
        ])
      ])
    ])
  }
  private func decode(_ value: JSONValue) throws -> ThreadPostDetail {
    try ThreadPostDetail.decode(
      value, timelinePath: ["threaded_conversation_with_injections_v2"],
      post: PostIdentity(postID: "synthetic-post"))
  }

  @Test func visibilityWrappedFocalPostConfirmsIdentityAndReadsItsAudience() throws {
    var value = try #require(tweet().objectValue)
    value.removeValue(forKey: "__typename")
    value["conversation_control_details"] = .object(["mode": .string("Community")])
    let wrapper = JSONValue.object([
      "__typename": .string("TweetWithVisibilityResults"),
      "tweet": .object(value),
    ])
    let detail = try decode(response(wrapper))
    #expect(detail.post == PostIdentity(postID: "synthetic-post"))
    #expect(detail.replyControl == .accountsYouFollow)
    #expect(!detail.managementAvailable)
  }

  @Test func onlyTheObservedInterstitialConfirmsAMediaWarning() throws {
    var inner = try #require(tweet().objectValue)
    inner.removeValue(forKey: "__typename")
    func wrapper(_ visibility: JSONValue?) -> JSONValue {
      var value: [String: JSONValue] = [
        "__typename": .string("TweetWithVisibilityResults"), "tweet": .object(inner),
      ]
      if let visibility { value["mediaVisibilityResults"] = visibility }
      return .object(value)
    }
    let empty = try decode(response(wrapper(.object([:]))))
    #expect(!empty.contentWarningVisible && empty.mediaWarning == nil)
    let unknown = try decode(
      response(wrapper(.object(["synthetic_future_visibility": .object([:])]))))
    #expect(!unknown.contentWarningVisible && unknown.mediaWarning == nil)
    let observed = try decode(
      response(
        wrapper(
          .object([
            "blurred_image_interstitial": .object([
              "opacity": .integer(1),
              "text": .object(["text": .string("X labeled this post as Adult Content.")]),
              "title": .object(["text": .string("Content warning: Adult Content")]),
            ])
          ]))))
    #expect(observed.contentWarningVisible)
    #expect(observed.mediaWarning?.title == "Content warning: Adult Content")
    #expect(observed.mediaWarning?.text == "X labeled this post as Adult Content.")
    #expect(observed.mediaIDs.isEmpty)
    #expect(!observed.managementAvailable)
    let absent = try decode(response(wrapper(nil)))
    #expect(!absent.contentWarningVisible && absent.mediaWarning == nil)
    let restricted = try decode(
      response(
        .object([
          "__typename": .string("TweetWithVisibilityResults"), "tweet": .object(inner),
          "mediaVisibilityResults": .object([
            "blurred_image_interstitial": .object([
              "title": .object(["text": .string("Content warning: Adult Content")])
            ])
          ]),
          "interstitial": .object(["text": .object(["text": .string("Restricted")])]),
        ])))
    #expect(!restricted.contentWarningVisible && restricted.mediaWarning == nil)
  }

  @Test func duplicateFocalWrappersUnionAnyAdditionalRestriction() throws {
    let inner = try #require(tweet().objectValue)
    let warning = JSONValue.object([
      "blurred_image_interstitial": .object([
        "title": .object(["text": .string("Content warning: Adult Content")])
      ])
    ])
    func wrapper(restricted: Bool) -> JSONValue {
      var value: [String: JSONValue] = [
        "__typename": .string("TweetWithVisibilityResults"), "tweet": .object(inner),
        "mediaVisibilityResults": warning,
      ]
      if restricted {
        value["interstitial"] = .object(["text": .object(["text": .string("Restricted")])])
      }
      return .object(value)
    }
    func decodeBoth(_ wrappers: [JSONValue]) throws -> ThreadPostDetail {
      let entries = wrappers.map { wrapper in
        JSONValue.object([
          "content": .object([
            "itemContent": .object(["tweet_results": .object(["result": wrapper])])
          ])
        ])
      }
      return try ThreadPostDetail.decode(
        .object([
          "threaded_conversation_with_injections_v2": .object([
            "instructions": .array([
              .object(["type": .string("TimelineAddEntries"), "entries": .array(entries)])
            ])
          ])
        ]), timelinePath: ["threaded_conversation_with_injections_v2"],
        post: PostIdentity(postID: "synthetic-post"))
    }
    #expect(
      try !decodeBoth([wrapper(restricted: false), wrapper(restricted: true)])
        .contentWarningVisible)
    #expect(
      try !decodeBoth([wrapper(restricted: true), wrapper(restricted: false)])
        .contentWarningVisible)
  }

  @Test func focalQuoteEvidenceRequiresAnExplicitMarkerAndConsistentDeclaredIdentity() throws {
    var value = try #require(tweet().objectValue)
    var legacy = try #require(value["legacy"]?.objectValue)
    #expect(try decode(response(.object(value))).quoteEvidence == .missing)
    legacy["is_quote_status"] = .bool(false)
    value["legacy"] = .object(legacy)
    #expect(try decode(response(.object(value))).quoteEvidence == .null)
    legacy["quoted_status_id_str"] = .string("synthetic-quoted")
    value["legacy"] = .object(legacy)
    #expect(try decode(response(.object(value))).quoteEvidence == .missing)
    legacy["is_quote_status"] = .bool(true)
    value["legacy"] = .object(legacy)
    #expect(
      try decode(response(.object(value))).quoteEvidence
        == .value(PostIdentity(postID: "synthetic-quoted")))
    value["quoted_status_result"] = .object(["result": tweet("synthetic-quoted")])
    #expect(
      try decode(response(.object(value))).quoteEvidence
        == .value(PostIdentity(postID: "synthetic-quoted")))
    value["quoted_tweet_results"] = .object(["result": tweet("different-quote")])
    #expect(try decode(response(.object(value))).quoteEvidence == .missing)
    value.removeValue(forKey: "quoted_tweet_results")
    var conflicting = try #require(tweet("synthetic-quoted").objectValue)
    var conflictingLegacy = try #require(conflicting["legacy"]?.objectValue)
    conflictingLegacy["id_str"] = .string("other")
    conflicting["legacy"] = .object(conflictingLegacy)
    value["quoted_status_result"] = .object(["result": .object(conflicting)])
    #expect(try decode(response(.object(value))).quoteEvidence == .missing)
    conflictingLegacy["id_str"] = .string("synthetic-quoted")
    conflicting["legacy"] = .object(conflictingLegacy)
    conflicting["__typename"] = .string("UnexpectedResult")
    value["quoted_status_result"] = .object(["result": .object(conflicting)])
    #expect(try decode(response(.object(value))).quoteEvidence == .missing)
    value["quoted_status_result"] = .object([
      "result": .object(["__typename": .string("TweetUnavailable")])
    ])
    #expect(
      try decode(response(.object(value))).quoteEvidence
        == .value(PostIdentity(postID: "synthetic-quoted")))
    legacy.removeValue(forKey: "quoted_status_id_str")
    value["legacy"] = .object(legacy)
    #expect(try decode(response(.object(value))).quoteEvidence == .missing)
  }

  @Test(arguments: [false, true]) func directItemAndModulePreserveOpaqueTopology(module: Bool)
    throws
  {
    let detail = try decode(response(tweet(), module: module))
    #expect(detail.author.userID == "synthetic-owner" && detail.parent == nil)
    #expect(detail.post == detail.conversation)
    #expect(detail.matches(text: "合成 🐦", mediaIDs: []))
    #expect(!detail.matches(text: "Different", mediaIDs: []))
  }
  @Test func embeddedQuoteWrongIdentityAndMissingConversationCannotConfirm() throws {
    var value = try #require(tweet("synthetic-other").objectValue)
    value["quoted_tweet_results"] = .object(["result": tweet()])
    #expect(throws: ThreadDetailError.unconfirmed) { try decode(response(.object(value))) }
    value = try #require(tweet().objectValue)
    var legacy = try #require(value["legacy"]?.objectValue)
    legacy.removeValue(forKey: "conversation_id_str")
    value["legacy"] = .object(legacy)
    #expect(throws: ThreadDetailError.unconfirmed) { try decode(response(.object(value))) }
    value = try #require(tweet().objectValue)
    value["__typename"] = .string("TweetTombstone")
    #expect(throws: ThreadDetailError.unconfirmed) { try decode(response(.object(value))) }
  }

  @Test func nestedQuoteAliasCannotHideAConflictingRelationshipOrConfirmTheFocalPost() throws {
    var value = try #require(tweet().objectValue)
    var legacy = try #require(value["legacy"]?.objectValue)
    legacy["is_quote_status"] = .bool(true)
    legacy["quoted_status_id_str"] = .string("synthetic-quoted")
    value["legacy"] = .object(legacy)
    value["nestedQuotedPostResults"] = .object(["result": tweet("synthetic-quoted")])
    #expect(
      try decode(response(.object(value))).quoteEvidence
        == .value(PostIdentity(postID: "synthetic-quoted")))
    value["nestedQuotedPostResults"] = .object(["result": tweet("different")])
    #expect(try decode(response(.object(value))).quoteEvidence == .missing)
    var other = try #require(tweet("other-focal").objectValue)
    other["nestedQuotedPostResults"] = .object(["result": tweet()])
    #expect(throws: ThreadDetailError.unconfirmed) { try decode(response(.object(other))) }
  }
  @Test func recoveryExpandsOnlyValidatedScalarRangesAndRequiresExactMediaIdentity() throws {
    var value = try #require(tweet().objectValue)
    var legacy = try #require(value["legacy"]?.objectValue)
    legacy["full_text"] = .string("🐦 https://t.co/a https://t.co/b")
    legacy["entities"] = .object([
      "urls": .array([
        .object([
          "indices": .array([.integer(2), .integer(16)]),
          "url": .string("https://t.co/a"), "expanded_url": .string("https://example.com/page"),
        ])
      ]),
      "media": .array([
        .object([
          "indices": .array([.integer(17), .integer(31)]),
          "url": .string("https://t.co/b"), "id_str": .string("synthetic-media"),
        ])
      ]),
    ])
    // Correct scalar positions are computed independently; emoji occupies one scalar.
    let text = try #require(legacy["full_text"]?.stringValue)
    #expect(text.unicodeScalars.count == 31)
    var entities = try #require(legacy["entities"]?.objectValue)
    var url = try #require(entities["urls"]?.arrayValue?.first?.objectValue)
    url["indices"] = .array([.integer(2), .integer(16)])
    var media = try #require(entities["media"]?.arrayValue?.first?.objectValue)
    media["indices"] = .array([.integer(17), .integer(31)])
    entities["urls"] = .array([.object(url)])
    entities["media"] = .array([.object(media)])
    legacy["entities"] = .object(entities)
    value["legacy"] = .object(legacy)
    let detail = try decode(response(.object(value)))
    #expect(detail.matches(text: "🐦 https://example.com/page", mediaIDs: ["synthetic-media"]))
    #expect(!detail.matches(text: "🐦 https://example.com/page", mediaIDs: ["other"]))
    url["indices"] = .array([.integer(0), .integer(16)])
    entities["urls"] = .array([.object(url)])
    legacy["entities"] = .object(entities)
    value["legacy"] = .object(legacy)
    #expect(
      try decode(response(.object(value))).matches(
        text: "🐦 https://example.com/page",
        mediaIDs: ["synthetic-media"]) == false)
  }
}
