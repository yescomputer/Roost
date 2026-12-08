import Foundation
import RoostContracts
import RoostDomain
import RoostIdentity
import RoostNetworking
import RoostProtocol
import Testing

@testable import RoostLive
@testable import RoostPlatform

struct MixedMediaThreadContractTests {
  private func fixture(_ name: String) throws -> JSONValue {
    let url = try #require(
      Bundle.module.url(
        forResource: name, withExtension: "json", subdirectory: "Fixtures/MixedThreads"))
    return try #require(
      JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url)).at(["payload"]))
  }

  @Test(arguments: ["two-three", "four-two", "three-four"])
  func officialThreadPairKeepsSharedParentAuthorAndExactOrderedMediaInFreshDetails(pair: String)
    throws
  {
    let names: [(String, String, Int)]
    switch pair {
    case "two-three":
      names = [
        ("two-three-root-create", "two-three-root-detail", 2),
        ("two-three-child-create", "two-three-child-detail", 3),
      ]
    case "four-two":
      names = [
        ("four-two-root-create", "four-two-root-detail", 4),
        ("four-two-child-create", "four-two-child-detail", 2),
      ]
    default:
      names = [
        ("three-four-root-create", "three-four-root-detail", 3),
        ("three-four-child-create", "three-four-child-detail", 4),
      ]
    }
    var root: PostIdentity?
    var author: UserIdentity?
    for (create, fresh, count) in names {
      let envelope = try fixture(create)
      #expect(envelope.at(["errors"]) == nil)
      let data = try #require(envelope.at(["data"]))
      let post = try LivePostPublisher.confirmPhotoVideoAcknowledgement(data)
      let tweet = try #require(data.at(["create_tweet", "tweet_results", "result"]))
      let detail = try ThreadPostDetail.decode(
        fixture(fresh), timelinePath: ["threaded_conversation_with_injections_v2"], post: post)
      let wire = try #require(tweet.at(["legacy", "extended_entities", "media"])?.arrayValue)
      let media = try wire.map { value in
        let type = try #require(value.at(["type"])?.stringValue)
        return PostMediaEvidence(
          id: try #require(value.at(["id_str"])?.stringValue),
          kind: try #require(PostMediaEvidence.Kind(rawValue: type)),
          altText: value.at(["ext_alt_text"])?.stringValue)
      }
      #expect(media.count == count && MixedMediaIntent.supported(media))
      #expect(Set(media.map(\.id)).count == count)
      #expect(media.filter { $0.kind == .photo }.allSatisfy { $0.altText == "[redacted]" })
      #expect(media.filter { $0.kind == .video }.allSatisfy { $0.altText == nil })
      #expect(detail.mediaEvidence == media && detail.mediaIDs == media.map(\.id))
      #expect(
        detail.managementAvailable && detail.quoteEvidence == .null && detail.communityID == nil)
      let currentAuthor = UserIdentity(
        userID: try #require(tweet.at(["core", "user_results", "result", "rest_id"])?.stringValue))
      #expect(detail.author == currentAuthor)
      #expect(detail.parent == root && detail.replyAuthor == (root == nil ? nil : author))
      #expect(detail.conversation == (root ?? post))
      #expect(tweet.at(["legacy", "conversation_id_str"]) == .string((root ?? post).postID))
      if root == nil {
        root = post
        author = currentAuthor
      } else {
        #expect(author == currentAuthor)
      }
      // The fixture preserves thread identities and entity indices. Body and ALT strings are redacted.
    }
  }

  @Test func threadProfilesUseObservedBatchFormsAndRemainSeparateFromOtherTargets() throws {
    let browser = try BrowserProfile(
      userAgent: "SYNTHETIC-WebKit/1", acceptLanguage: "en", source: .runtime)
    let catalog = ReviewedPublishingCatalog()
    for (version, target, batch) in [
      (9, DraftTarget.newPost, "BatchFirst"),
      (10, DraftTarget.reply(PostIdentity(postID: "synthetic-parent")), "BatchSubsequent"),
    ] {
      let profile = try #require(
        catalog.createPhotoVideoThread(browser: browser, target: target, mediaCount: 2))
      let id: EndpointID = version == 9 ? .xgql317Web9 : .xgql317Web10
      let record = try #require(EndpointRegistry.bundled.reviewed(id))
      #expect(profile.endpoint.key == record.key)
      #expect(try record.variables()["batch_compose"] == .string(batch))
      #expect(
        try record.variables()["semantic_annotation_options"]
          == .object(["source": .string("UniversalLink")]))
      #expect(record.features?.count == 37 && record.fieldToggles == nil)
      let expected = version == 9 ? ["tweet_text", "media"] : ["tweet_text", "media", "reply"]
      #expect(record.requestVariables == expected)
      var values: [String: JSONValue] = [
        "tweet_text": .string("Synthetic colour note"),
        "media": .object([
          "media_entities": .array([
            .object(["media_id": .string("synthetic-photo"), "tagged_users": .array([])]),
            .object(["media_id": .string("synthetic-video"), "tagged_users": .array([])]),
          ]), "possibly_sensitive": .bool(false),
        ]),
      ]
      if case .reply(let parent) = target {
        values["reply"] = .object([
          "in_reply_to_tweet_id": .string(parent.postID), "exclude_reply_user_ids": .array([]),
        ])
      }
      let request = try GraphQLEncoder.encode(
        url: profile.endpoint.baseURL, payload: profile.payload(values), encoding: .postObject)
      let body = try JSONDecoder().decode(JSONValue.self, from: #require(request.httpBody))
      #expect(body.at(["variables", "media"]) == values["media"])
      #expect(body.at(["variables", "reply"]) == values["reply"])
      #expect(body.at(["variables", "batch_compose"]) == .string(batch))
      #expect(body.at(["features"]) == record.features.map(JSONValue.object))
      #expect(body.at(["queryId"]) == record.operationID.map(JSONValue.string))
      #expect(body.at(["fieldToggles"]) == nil)
      for unexpected in ["attachment_url", "semantic_annotation_ids", "broadcast", "card_uri"] {
        #expect(throws: (any Error).self) {
          try profile.payload([unexpected: .string("synthetic")])
        }
      }
    }
    for count in [0, 1, 5] {
      #expect(
        catalog.createPhotoVideoThread(browser: browser, target: .newPost, mediaCount: count) == nil
      )
    }
    #expect(
      catalog.createPhotoVideoThread(
        browser: browser, target: .quote(.init(postID: "synthetic")), mediaCount: 2) == nil)
    #expect(
      catalog.createPhotoVideoThread(
        browser: browser, target: .reply(.init(postID: "")), mediaCount: 2) == nil)
  }
}
