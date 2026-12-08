import Foundation
import RoostDomain
import RoostIdentity
import RoostText
import Testing

@testable import RoostProtocol

/// The CE-13a wire shapes, loaded from the request fixtures that contract-cases points at.
/// Response-only fixtures cannot stand in for serialization; these are the request bodies.
struct PostOptionsWireTests {
  private static func request(_ contract: String, _ folder: String, _ name: String) throws
    -> JSONValue
  {
    let url = try #require(
      Bundle.module.url(
        forResource: name, withExtension: "json", subdirectory: "Fixtures/\(folder)")
    )
    let fixture = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
    #expect(fixture.at(["contractID"]) == .string(contract))
    return try #require(fixture.at(["payload", "request", "variables"]))
  }

  @Test(arguments: [
    "create-reply-community", "create-reply-network", "create-reply-mentioned",
    "create-reply-verified", "create-reply-everyone", "create-ai-only", "create-paid-only",
    "create-both-disclosures", "create-media-warning", "create-media-warning-all",
  ])
  func creationFixturesAreLoadable(_ name: String) throws {
    let variables = try Self.request("XGQL-317", "CreateTweetOptions", name)
    #expect(variables.objectValue != nil)
  }

  @Test(arguments: [
    "add-disclosure-ai", "add-disclosure-paid", "add-disclosure-both", "delete-disclosure",
  ])
  func managementRequestFixturesAreLoadable(_ name: String) throws {
    let contract = name == "delete-disclosure" ? "XGQL-119" : "XGQL-118"
    #expect(try Self.request(contract, "ContentDisclosure", name).objectValue != nil)
  }

  @Test(arguments: [
    "disclosure-ack-web", "disclosure-error-synthetic", "disclosure-incomplete-synthetic",
  ])
  func addResponseFixturesAreLoadable(_ name: String) throws {
    let url = try #require(
      Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures/XGQL-118")
    )
    let fixture = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
    #expect(fixture.at(["contractID"]) == .string("XGQL-118"))
    #expect(fixture.at(["payload"]) != nil)
  }

  @Test(arguments: [
    "disclosure-ack-web", "disclosure-error-synthetic", "disclosure-incomplete-synthetic",
  ])
  func deleteResponseFixturesAreLoadable(_ name: String) throws {
    let url = try #require(
      Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures/XGQL-119")
    )
    let fixture = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
    #expect(fixture.at(["contractID"]) == .string("XGQL-119"))
    #expect(fixture.at(["payload"]) != nil)
  }

  @Test(arguments: [
    "management-community-ack-synthetic", "management-not-eligible-synthetic",
    "management-malformed-synthetic",
  ])
  func replyManagementFixturesAreLoadable(_ name: String) throws {
    let url = try #require(
      Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures/RWEB-034")
    )
    let fixture = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
    #expect(fixture.at(["contractID"]) == .string("RWEB-034"))
    #expect(fixture.at(["payload"]) != nil)
  }

  @Test func partialPostObjectKeepsTheLastStatedDeclaration() throws {
    let account = AccountID(userID: "SYNTHETIC-viewer")
    let profile = try NormalizationProfile(
      name: "synthetic", version: 1, timelinePath: [], indexUnit: .utf16)
    func context(_ revision: String) -> NormalizationContext {
      NormalizationContext(
        query: QueryIdentity(account: account, timeline: .home), direction: .refresh,
        responseRevision: revision)
    }
    var full = NormalizationState(profile: profile, context: context("full"))
    _ = try full.post(
      .object([
        "__typename": .string("Tweet"), "rest_id": .string("SYNTHETIC-post"),
        "legacy": .object(["full_text": .string("SYNTHETIC text")]),
        "content_disclosure": .object([
          "advertising_disclosure": .object(["is_paid_promotion": .bool(true)])
        ]),
      ]), depth: 0, visited: [])
    #expect(
      full.entities.posts.first?.disclosure
        == .value(ContentDisclosure(paidPromotion: true, aiGeneratedMedia: false)))
    var partial = NormalizationState(profile: profile, context: context("partial"))
    _ = try partial.post(
      .object([
        "__typename": .string("TweetPreviewDisplay"), "rest_id": .string("SYNTHETIC-post"),
      ]), depth: 0, visited: [])
    #expect(partial.entities.posts.first?.disclosure == .missing)
  }

  @Test func eachCreationReplyChoiceHasItsObservedObjectOrNone() throws {
    let cases: [(String, String?)] = [
      ("create-reply-community", "Community"),
      ("create-reply-network", "MyNetwork"),
      ("create-reply-mentioned", "ByInvitation"),
      ("create-reply-verified", "Verified"),
    ]
    for (name, mode) in cases {
      let variables = try Self.request("XGQL-317", "CreateTweetOptions", name)
      let object = try #require(variables.at(["conversation_control"])?.objectValue)
      #expect(Set(object.keys) == ["mode"])
      #expect(object["mode"] == .string(mode ?? ""))
      let tweet = JSONValue.object([
        "__typename": .string("Tweet"), "rest_id": .string("synthetic-post"),
        "legacy": .object([:]),
        "conversation_control_details": .object(["mode": .string(mode ?? "")]),
      ])
      let control = ReplyControl.decode(tweet)
      #expect(control.wireMode == mode)
    }
    let everyone = try Self.request("XGQL-317", "CreateTweetOptions", "create-reply-everyone")
    #expect(everyone.at(["conversation_control"]) == nil)
    #expect(
      ReplyControl.decode(
        .object([
          "__typename": .string("Tweet"), "rest_id": .string("synthetic-post"),
          "legacy": .object([:]),
        ])) == .everyone)
  }

  @Test func unknownAndMalformedReplyControlsNeverBecomeAKnownAudience() throws {
    func tweet(_ details: JSONValue?) -> JSONValue {
      var object: [String: JSONValue] = [
        "__typename": .string("Tweet"), "rest_id": .string("synthetic-post"),
        "legacy": .object([:]),
      ]
      if let details { object["conversation_control_details"] = details }
      return .object(object)
    }
    #expect(
      ReplyControl.decode(tweet(.object(["mode": .string("FutureMode")])))
        == .unsupported("FutureMode"))
    #expect(ReplyControl.decode(tweet(.object(["mode": .string("")]))) == .unavailable)
    #expect(ReplyControl.decode(tweet(.object(["mode": .integer(1)]))) == .unavailable)
    #expect(ReplyControl.decode(tweet(.null)) == .unavailable)
    #expect(ReplyControl.decode(tweet(.string("Community"))) == .unavailable)
    #expect(ReplyControl.decode(.object(["__typename": .string("Tweet")])) == .unavailable)
  }

  @Test func capabilityReadPermitsTheFeatureOnlyWhenARecordIsAvailable() throws {
    func settings(_ values: [JSONValue]) -> JSONValue {
      .object(["get_conversation_control_settings": .object(["settings": .array(values)])])
    }
    #expect(
      try ReplyControlCapability.canChange(
        settings([.object(["available": .bool(true), "policy": .string("MyNetwork")])])))
    #expect(
      try !ReplyControlCapability.canChange(
        settings([.object(["available": .bool(false), "policy": .string("MyNetwork")])])))
    #expect(try !ReplyControlCapability.canChange(settings([])))
    #expect(throws: ThreadDetailError.self) {
      try ReplyControlCapability.canChange(
        settings([.object(["policy": .string("MyNetwork")])]))
    }
    #expect(throws: ThreadDetailError.self) {
      try ReplyControlCapability.canChange(
        settings([
          .object(["available": .bool(true), "policy": .string("MyNetwork")]),
          .object(["available": .bool(true), "policy": .string("MyNetwork")]),
        ]))
    }
    #expect(throws: ThreadDetailError.self) {
      try ReplyControlCapability.canChange(.object(["settings": .array([])]))
    }
  }

  @Test func creationDisclosureShapesMatchTheObservedObjects() throws {
    let ai = try Self.request("XGQL-317", "CreateTweetOptions", "create-ai-only")
    let aiDisclosure = try #require(ai.at(["content_disclosure", "ai_generated_disclosure"]))
    #expect(aiDisclosure.at(["has_ai_generated_media"]) == .bool(true))
    #expect(ai.at(["content_disclosure", "advertising_disclosure"]) == nil)

    let paid = try Self.request("XGQL-317", "CreateTweetOptions", "create-paid-only")
    #expect(
      paid.at(["content_disclosure", "advertising_disclosure", "is_paid_promotion"])
        == .bool(true))
    #expect(paid.at(["content_disclosure", "ai_generated_disclosure"]) == nil)

    let both = try Self.request("XGQL-317", "CreateTweetOptions", "create-both-disclosures")
    #expect(
      both.at(["content_disclosure", "advertising_disclosure", "is_paid_promotion"])
        == .bool(true))
    #expect(
      both.at(["content_disclosure", "ai_generated_disclosure", "has_ai_generated_media"])
        == .bool(true))

    let warning = try Self.request("XGQL-317", "CreateTweetOptions", "create-media-warning")
    #expect(warning.at(["media", "possibly_sensitive"]) == .bool(false))
    #expect(warning.at(["media", "media_entities"])?.arrayValue?.isEmpty == false)
  }

  @Test func postHocDisclosureRequestsUseObservedShapes() throws {
    let addAI = try Self.request("XGQL-118", "ContentDisclosure", "add-disclosure-ai")
    #expect(addAI.at(["tweet_id"]) != nil)
    #expect(addAI.at(["ai_generated_disclosure", "has_ai_generated_media"]) == .bool(true))
    #expect(addAI.at(["advertising_disclosure"]) == nil)

    let addPaid = try Self.request("XGQL-118", "ContentDisclosure", "add-disclosure-paid")
    #expect(addPaid.at(["advertising_disclosure", "is_paid_promotion"]) == .bool(true))
    #expect(addPaid.at(["ai_generated_disclosure"]) == nil)

    let addBoth = try Self.request("XGQL-118", "ContentDisclosure", "add-disclosure-both")
    #expect(addBoth.at(["advertising_disclosure", "is_paid_promotion"]) == .bool(true))
    #expect(addBoth.at(["ai_generated_disclosure"]) != nil)

    let delete = try Self.request("XGQL-119", "ContentDisclosure", "delete-disclosure")
    #expect(Set(delete.objectValue?.keys.map { String($0) } ?? []) == ["tweet_id"])
  }

  @Test func disclosureDecodingDistinguishesDeclaredDetectedAndCleared() throws {
    func tweet(_ disclosure: JSONValue?) -> JSONValue {
      var object: [String: JSONValue] = [
        "__typename": .string("Tweet"), "rest_id": .string("synthetic-post"),
        "legacy": .object([:]),
      ]
      if let disclosure { object["content_disclosure"] = disclosure }
      return .object(object)
    }
    let declared = ContentDisclosure.decodeTweet(
      tweet(
        .object([
          "ai_generated_disclosure": .object([
            "has_ai_generated_media": .bool(true),
            "ai_generated_detection_source": .string("UserDeclared"),
          ])
        ])))
    #expect(
      declared
        == .value(
          ContentDisclosure(
            paidPromotion: false, aiGeneratedMedia: true,
            aiDetectionSource: "UserDeclared")))
    if case .value(let value) = declared {
      #expect(value.aiLabel == .declaredByAuthor)
      #expect(value.canEditDeclarations)
      #expect(value.labels == [.ai(.declaredByAuthor)])
    }
    let detected = ContentDisclosure.decodeTweet(
      tweet(
        .object([
          "ai_generated_disclosure": .object([
            "has_ai_generated_media": .bool(true),
            "ai_generated_detection_source": .string("AutomatedDetection"),
          ])
        ])))
    if case .value(let value) = detected {
      #expect(value.aiLabel == .detected)
      #expect(!value.canEditDeclarations)
    } else {
      Issue.record("detected disclosure did not decode")
    }
    #expect(ContentDisclosure.decodeTweet(tweet(nil)) == .null)
    #expect(ContentDisclosure.decodeTweet(tweet(.null)) == .null)
    #expect(
      ContentDisclosure.decodeTweet(
        tweet(.object(["advertising_disclosure": .object(["is_paid_promotion": .string("yes")])])))
        == .missing)
    #expect(ContentDisclosure.decodeTweet(tweet(.string("AI"))) == .missing)
    let both = ContentDisclosure.decodeTweet(
      tweet(
        .object([
          "advertising_disclosure": .object(["is_paid_promotion": .bool(true)]),
          "ai_generated_disclosure": .object(["has_ai_generated_media": .bool(true)]),
        ])))
    if case .value(let value) = both {
      #expect(value.labels.count == 2 && value.aiLabel == .unspecified)
      #expect(!value.canEditDeclarations)
    } else {
      Issue.record("both disclosures did not decode")
    }
  }

}
