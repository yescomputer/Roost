import Foundation
import RoostDomain
import RoostIdentity
import RoostText
import Testing

@testable import RoostProtocol

struct PostManagementTests {
  @Test func hiddenReplyProjectionKeepsConversationAndReplyAuthorForItsOwnDetailEntry() async throws
  {
    let value = try fixture("XGQL-373", "management-hidden-web")
    let profile = try NormalizationProfile(
      name: "hidden", version: 1,
      timelinePath: ["tweet", "result", "timeline_response", "timeline"], indexUnit: .unicodeScalar)
    let result = try await TimelineResponseShape.hiddenReplies.normalize(
      try #require(value.at(["payload", "data"])), profile: profile,
      context: NormalizationContext(
        query: QueryIdentity(
          account: AccountID(userID: "synthetic-513b2ab6ad851e5b7f9c7db7"),
          timeline: .hiddenReplies, owner: "synthetic-fa37f1e8a6283cb506dc5c87"),
        direction: .refresh,
        responseRevision: "fixture"))
    let post = try #require(result.entities.posts.first)
    #expect(post.replyTo == .value(PostIdentity(postID: "synthetic-fa37f1e8a6283cb506dc5c87")))
    #expect(post.replyAuthor == .value(UserIdentity(userID: "synthetic-513b2ab6ad851e5b7f9c7db7")))
    #expect(post.conversation == .value(PostIdentity(postID: "synthetic-fa37f1e8a6283cb506dc5c87")))
  }
  private func fixture(_ contract: String, _ name: String) throws -> JSONValue {
    let url = try #require(
      Bundle.module.url(
        forResource: name, withExtension: "json",
        subdirectory: "Fixtures/" + contract))
    return try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
  }
  @Test(arguments: [
    "RWEB-033", "RWEB-034", "RWEB-035", "RWEB-036", "RWEB-037",
    "XGQL-373", "XGQL-379", "XGQL-153", "RWEB-038", "RWEB-039",
  ])
  func eachObservedContractLoadsDistinctActualAndSyntheticAnswers(_ contract: String) throws {
    let directory = ["RWEB-036", "RWEB-037", "XGQL-373"].contains(contract)
    let actualName =
      contract == "RWEB-033"
      ? "capability-web"
      : directory ? "management-empty-web" : "management-ack-web"
    let actual = try fixture(contract, actualName)
    #expect(actual.at(["provenance"]) == .string("redacted-capture"))
    #expect(actual.at(["contractID"]) == .string(contract))
    let data = try #require(actual.at(["payload", "data"]))
    switch contract {
    case "RWEB-033":
      #expect(try ReplyControlCapability.supportsFollowing(data))
      let negative = try fixture(contract, "capability-unavailable-synthetic")
      #expect(
        try !ReplyControlCapability.supportsFollowing(
          try #require(negative.at(["payload", "data"]))))
    case "XGQL-379", "XGQL-153":
      try ProfilePostPin.acknowledgement(data, pinning: contract == "XGQL-379")
    case "RWEB-034": #expect(data.at(["tweet_conversation_control_put"]) == .string("Done"))
    case "RWEB-035": #expect(data.at(["tweet_conversation_control_delete"]) == .string("Done"))
    case "RWEB-038": #expect(data.at(["tweet_moderate_put"]) == .string("Done"))
    case "RWEB-039": #expect(data.at(["tweet_unmoderate_put"]) == .string("Done"))
    default: break
    }
    if contract != "RWEB-033" {
      let negative = try fixture(
        contract,
        directory
          ? "management-nonempty-synthetic"
          : "management-incomplete-synthetic")
      #expect(negative.at(["provenance"]) == .string("synthetic"))
      if contract == "XGQL-379" || contract == "XGQL-153" {
        #expect(throws: ThreadDetailError.unconfirmed) {
          try ProfilePostPin.acknowledgement(
            try #require(negative.at(["payload", "data"])),
            pinning: contract == "XGQL-379")
        }
      }
    }
    let refusal = try fixture(contract, "management-error-synthetic")
    #expect(refusal.at(["payload", "data"]) == .null)
    #expect(
      refusal.at(["payload", "errors"])?.arrayValue?.first?.at(["code"])?.integerValue == 403)
  }
  @Test(
    arguments: ["RWEB-036", "RWEB-037"], ["management-empty-web", "management-nonempty-synthetic"])
  func relationshipDirectoriesResetWithoutInventingBooleans(_ contract: String, _ name: String)
    async throws
  {
    let path =
      contract == "RWEB-036"
      ? ["viewer", "timeline", "timeline"]
      : ["viewer", "muting_timeline", "timeline"]
    let profile = try NormalizationProfile(
      name: "management", version: 1, timelinePath: path,
      indexUnit: .unicodeScalar)
    let query = QueryIdentity(
      account: AccountID(userID: "synthetic-owner"),
      timeline: .relationshipDirectory, owner: "synthetic-owner",
      child: contract == "RWEB-036" ? "blocked" : "muted")
    let value = try fixture(contract, name)
    let result = try await RelationshipDirectoryNormalizer.normalize(
      try #require(value.at(["payload", "data"])), profile: profile,
      context: NormalizationContext(query: query, direction: .refresh, responseRevision: "fixture"))
    #expect(result.patch.instructions.first == .clear)
    #expect(result.entities.users.count == (name == "management-empty-web" ? 0 : 1))
    #expect(
      result.entities.relationships.allSatisfy { patch in
        [RelationshipField.muted, .blocked].allSatisfy { field in
          guard let value = patch.fields[field], case .value = value else { return true }
          return false
        }
      })
    #expect(result.entities.posts.isEmpty)
  }
  /// A Premium account's pin is also added to Highlights; the pin list may carry other keys.
  @Test func pinAcknowledgementAcceptsHighlightsAndPinListIgnoresOtherKeys() throws {
    for highlights: JSONValue? in [.bool(true), .bool(false), nil] {
      var ack: [String: JSONValue] = ["message": .string("Synthetic ACK")]
      ack["added_tweet_to_highlights"] = highlights
      try ProfilePostPin.acknowledgement(.object(["pin_tweet": .object(ack)]), pinning: true)
    }
    #expect(throws: ThreadDetailError.unconfirmed) {
      try ProfilePostPin.acknowledgement(
        .object([
          "pin_tweet": .object([
            "message": .string("Synthetic ACK"), "added_tweet_to_highlights": .string("yes"),
          ])
        ]), pinning: true)
    }
    let owner = UserIdentity(userID: "synthetic-owner")
    let data: JSONValue = .object([
      "user": .object([
        "result": .object([
          "__typename": .string("User"), "rest_id": .string(owner.userID),
          "pinned_items": .object([
            "tweet_ids_str": .array([.string("synthetic-post")]),
            "highlighted_tweet_ids": .array([]),
          ]),
        ])
      ])
    ])
    #expect(
      try ProfilePostPin.decode(data, owner: owner)
        == .post(PostIdentity(postID: "synthetic-post")))
  }
  /// Hidden replies may come with cursors, tombstones, visibility wrappers and other
  /// instructions; each is skipped instead of making the list unknown.
  @Test func hiddenRepliesSkipCursorsTombstonesAndOtherInstructions() throws {
    let root = "synthetic-root"
    func reply(_ id: String) -> JSONValue {
      .object([
        "__typename": .string("Tweet"), "rest_id": .string(id),
        "core": .object(["user_results": .object(["result": .object(["rest_id": .string("a")])])]),
        "legacy": .object([
          "id_str": .string(id), "conversation_id_str": .string(root),
          "user_id_str": .string("a"), "in_reply_to_status_id_str": .string(root),
        ]),
      ])
    }
    func item(_ result: JSONValue) -> JSONValue {
      .object([
        "content": .object([
          "__typename": .string("TimelineTimelineItem"),
          "itemContent": .object(["tweet_results": .object(["result": result])]),
        ])
      ])
    }
    let entries: [JSONValue] =
      (0..<25).map { item(reply("synthetic-\($0)")) } + [
        item(
          .object([
            "__typename": .string("TweetWithVisibilityResults"), "tweet": reply("wrapped"),
          ])),
        item(.object(["__typename": .string("TweetTombstone")])),
        .object([
          "content": .object([
            "__typename": .string("TimelineTimelineCursor"), "value": .string("next"),
          ])
        ]),
      ]
    let data: JSONValue = .object([
      "tweet": .object([
        "result": .object([
          "rest_id": .string(root),
          "timeline_response": .object([
            "timeline": .object([
              "instructions": .array([
                .object(["type": .string("TimelineClearCache")]),
                .object(["type": .string("TimelineAddEntries"), "entries": .array(entries)]),
              ])
            ])
          ]),
        ])
      ])
    ])
    let state = try HiddenRepliesSnapshot.decode(data, root: PostIdentity(postID: root))
    #expect(state.state(of: PostIdentity(postID: "synthetic-24")) == .hidden)
    #expect(state.state(of: PostIdentity(postID: "wrapped")) == .hidden)
    #expect(state.state(of: PostIdentity(postID: "absent")) == .unknown)
  }
  @Test func observedPinAndHiddenStateUseIndependentFreshReadShapes() throws {
    let owner = UserIdentity(userID: "synthetic-513b2ab6ad851e5b7f9c7db7")
    let pinned = try fixture("XGQL-438", "profile-pin-native-web")
    let restored = try fixture("XGQL-438", "profile-pin-restored-web")
    #expect(
      try ProfilePostPin.decode(try #require(pinned.at(["payload", "data"])), owner: owner)
        == .post(PostIdentity(postID: "synthetic-fa37f1e8a6283cb506dc5c87")))
    #expect(
      try ProfilePostPin.decode(try #require(restored.at(["payload", "data"])), owner: owner)
        == .none)
    let hidden = try fixture("XGQL-373", "management-hidden-web")
    let data = try #require(hidden.at(["payload", "data"]))
    let state = try HiddenRepliesSnapshot.decode(
      data, root: PostIdentity(postID: "synthetic-fa37f1e8a6283cb506dc5c87"))
    #expect(state.state(of: PostIdentity(postID: "synthetic-d62a71d1d8da26930ebda5d0")) == .hidden)
    #expect(state.state(of: PostIdentity(postID: "other-reply")) == .unknown)
    #expect(!state.explicitlyEmpty)
    #expect(throws: ThreadDetailError.unconfirmed) {
      try HiddenRepliesSnapshot.decode(data, root: PostIdentity(postID: "other-root"))
    }
    let empty = try fixture("XGQL-373", "management-empty-web")
    let emptyState = try HiddenRepliesSnapshot.decode(
      try #require(empty.at(["payload", "data"])),
      root: PostIdentity(postID: "synthetic-fa37f1e8a6283cb506dc5c87"))
    #expect(
      emptyState.state(of: PostIdentity(postID: "synthetic-d62a71d1d8da26930ebda5d0")) == .visible)
  }
  @Test func directoryRejectsAnotherViewingAccountAndUnsupportedKind() async throws {
    let profile = try NormalizationProfile(
      name: "management", version: 1,
      timelinePath: ["viewer", "timeline", "timeline"], indexUnit: .unicodeScalar)
    for (owner, child) in [("different", "blocked"), ("synthetic-owner", "paid")] {
      await #expect(throws: NormalizationError.unexpectedIdentity) {
        try await RelationshipDirectoryNormalizer.normalize(
          .object(["viewer": .object([:])]),
          profile: profile,
          context: NormalizationContext(
            query: QueryIdentity(
              account: AccountID(userID: "synthetic-owner"), timeline: .relationshipDirectory,
              owner: owner, child: child), direction: .refresh, responseRevision: "fixture"))
      }
    }
  }
  @Test(arguments: ["management-empty-web", "management-nonempty-synthetic"])
  func hiddenDirectoryClearIsASnapshotNotAnUnhideConfirmation(_ name: String) async throws {
    let profile = try NormalizationProfile(
      name: "hidden", version: 1,
      timelinePath: ["tweet", "result", "timeline_response", "timeline"], indexUnit: .unicodeScalar)
    let value = try fixture("XGQL-373", name)
    let result = try await TimelineResponseShape.hiddenReplies.normalize(
      try #require(value.at(["payload", "data"])), profile: profile,
      context: NormalizationContext(
        query: QueryIdentity(
          account: AccountID(userID: "synthetic-owner"),
          timeline: .hiddenReplies, owner: "synthetic-root"), direction: .refresh,
        responseRevision: "fixture"))
    #expect(result.patch.instructions.first == .clear)
    #expect(result.entities.posts.count == (name == "management-empty-web" ? 0 : 1))
  }
  @Test func replyStateAndCapabilityRemainSeparateAndUnknownModesCannotBecomeFollowing() throws {
    let base: [String: JSONValue] = [
      "__typename": .string("Tweet"), "rest_id": .string("root"),
      "legacy": .object([:]),
    ]
    #expect(ReplyControl.decode(.object(base)) == .everyone)
    for (mode, expected) in [
      ("Community", ReplyControl.accountsYouFollow), ("MyNetwork", .network),
      ("ByInvitation", .mentionedOnly), ("Verified", .verified),
      ("FutureMode", .unsupported("FutureMode")),
    ] {
      var value = base
      value["conversation_control_details"] = .object(["mode": .string(mode)])
      #expect(ReplyControl.decode(.object(value)) == expected)
    }
    var malformed = base
    malformed["conversation_control_details"] = .null
    #expect(ReplyControl.decode(.object(malformed)) == .unavailable)
    #expect(ReplyControl.decode(.object([:])) == .unavailable)
    #expect(throws: ThreadDetailError.unconfirmed) {
      try ReplyControlCapability.supportsFollowing(
        .object([
          "get_conversation_control_settings": .object([
            "settings": .array([
              .object(["policy": .string("MyNetwork"), "available": .bool(true)]),
              .object(["policy": .string("MyNetwork"), "available": .bool(false)]),
            ])
          ])
        ]))
    }
  }
  @Test func profilePinRequiresOwnerAndExactKnownShape() throws {
    func data(_ items: JSONValue?, id: String = "owner") -> JSONValue {
      var user: [String: JSONValue] = ["__typename": .string("User"), "rest_id": .string(id)]
      user["pinned_items"] = items
      return .object(["user": .object(["result": .object(user)])])
    }
    let owner = UserIdentity(userID: "owner")
    #expect(try ProfilePostPin.decode(data(.object([:])), owner: owner) == .none)
    #expect(
      try ProfilePostPin.decode(
        data(.object(["tweet_ids_str": .array([.string("post")])])),
        owner: owner) == .post(PostIdentity(postID: "post")))
    // Other keys beside the pin list are ignored.
    #expect(
      try ProfilePostPin.decode(data(.object(["unknown": .array([])])), owner: owner) == .none)
    for value in [
      data(nil), data(.null), data(.object([:]), id: "other"),
      data(.object(["tweet_ids_str": .array([.string("a"), .string("b")])])),
    ] {
      #expect(throws: ThreadDetailError.unconfirmed) {
        try ProfilePostPin.decode(value, owner: owner)
      }
    }
  }
}
