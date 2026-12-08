import Foundation
import RoostContracts
import RoostDomain
import RoostIdentity
import RoostNetworking
import RoostProtocol
import Testing

@testable import RoostLive
@testable import RoostPlatform

struct CommunityMediaContractTests {
  private func fixture(_ name: String) throws -> JSONValue {
    let url = try #require(
      Bundle.module.url(
        forResource: name, withExtension: "json", subdirectory: "Fixtures/CommunityMixed"))
    return try #require(
      JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url)).at(["payload"]))
  }

  // Each pair comes from its own real create and later independent focal detail.
  @Test(arguments: ["two", "three", "four"])
  func actualCommunityACKAndIndependentFocalKeepCommunityAuthorTopologyAndOrderedMedia(
    label: String
  ) throws {
    let envelope = try fixture(label + "-create")
    #expect(envelope.at(["errors"]) == nil)
    let data = try #require(envelope.at(["data"]))
    let post = try CommunityPostIntent.acknowledgement(data)
    let result = try #require(data.at(["create_tweet", "tweet_results", "result"]))
    let tweet = result.at(["tweet"]) ?? result
    let detail = try ThreadPostDetail.decode(
      fixture(label + "-detail"), timelinePath: ["threaded_conversation_with_injections_v2"],
      post: post)
    let wire = try #require(tweet.at(["legacy", "extended_entities", "media"])?.arrayValue)
    let media = try wire.map { value in
      let type = try #require(value.at(["type"])?.stringValue)
      return PostMediaEvidence(
        id: try #require(value.at(["id_str"])?.stringValue),
        kind: try #require(PostMediaEvidence.Kind(rawValue: type)),
        altText: value.at(["ext_alt_text"])?.stringValue)
    }
    let count = label == "two" ? 2 : label == "three" ? 3 : 4
    #expect(media.count == count && MixedMediaIntent.supported(media))
    #expect(Set(media.map(\.id)).count == count)
    #expect(
      media.filter { $0.kind == .photo }.allSatisfy {
        $0.altText == (label == "two" ? "[redacted]" : nil)
      })
    #expect(media.filter { $0.kind == .video }.allSatisfy { $0.altText == nil })
    #expect(detail.mediaEvidence == media && detail.mediaIDs == media.map(\.id))
    let author = UserIdentity(
      userID: try #require(tweet.at(["core", "user_results", "result", "rest_id"])?.stringValue))
    let community = try #require(tweet.at(["community_results", "result", "id_str"])?.stringValue)
    #expect(detail.author == author && detail.communityID == community)
    #expect(detail.parent == nil && detail.replyAuthor == nil && detail.conversation == post)
    #expect(detail.managementAvailable && detail.quoteEvidence == .null)
    #expect(tweet.at(["legacy", "conversation_id_str"]) == .string(post.postID))
    // Original body and distinct photo ALTs are checked in the private byte-bound evidence.
    // Conservative redaction retains their original indices, so this is not a full-text proof.
  }

  @Test(arguments: ["three", "four"])
  func currentOfficialCandidateRequestsKeepProfileAudienceAndTheExactMediaOrder(label: String)
    throws
  {
    let request = try fixture(label + "-request")
    let object = try #require(request.objectValue)
    let variables = try #require(request.at(["variables"])?.objectValue)
    #expect(Set(object.keys) == ["queryId", "variables", "features"])
    #expect(
      Set(variables.keys) == [
        "broadcast", "disallowed_reply_options", "media", "semantic_annotation_ids",
        "semantic_annotation_options", "tweet_text",
      ])
    #expect(variables["broadcast"] == .bool(true))
    #expect(variables["disallowed_reply_options"] == .null)
    #expect(variables["semantic_annotation_options"] == .object(["source": .string("Profile")]))
    #expect(request.at(["features"])?.objectValue?.count == 38)
    #expect(request.at(["features", "responsive_web_made_on_x_label_enabled"]) == .bool(false))
    let target = try #require(variables["semantic_annotation_ids"]?.arrayValue)
    #expect(target.count == 1)
    let media = try #require(variables["media"]?.at(["media_entities"])?.arrayValue)
    #expect(media.count == (label == "three" ? 3 : 4))
    #expect(media.allSatisfy { $0.at(["tagged_users"]) == .array([]) })
    #expect(variables["media"]?.at(["possibly_sensitive"]) == .bool(false))
    let envelope = try fixture(label + "-create")
    let data = try #require(envelope.at(["data"]))
    let post = try CommunityPostIntent.acknowledgement(data)
    let detail = try ThreadPostDetail.decode(
      fixture(label + "-detail"), timelinePath: ["threaded_conversation_with_injections_v2"],
      post: post)
    #expect(detail.mediaIDs == media.compactMap { $0.at(["media_id"])?.stringValue })
    #expect(detail.communityID == target.first?.at(["entity_id"])?.stringValue)
    // Query ID, fixed string enumerations and body text remain conservatively redacted.
    // These candidate fixtures do not review or enable XGQL-317.web.11.
  }

  private func values(count: Int) -> [String: JSONValue] {
    [
      "tweet_text": .string("A colour note."),
      "media": .object([
        "media_entities": .array(
          (0..<count).map {
            .object(["media_id": .string("synthetic-media-\($0)"), "tagged_users": .array([])])
          }), "possibly_sensitive": .bool(false),
      ]),
      "semantic_annotation_ids": .array([
        .object([
          "group_id": .string("8"), "domain_id": .string("31"),
          "entity_id": .string("synthetic-community"),
        ])
      ]),
    ]
  }

  @Test func unreviewedCommunityMediaProfileRemainsClosedAndTextProfileStaysSeparate() throws {
    let browser = try BrowserProfile(
      userAgent: "SYNTHETIC-WebKit/1", acceptLanguage: "en", source: .runtime)
    let catalog = ReviewedCommunityPublishingCatalog()
    #expect(EndpointRegistry.bundled.reviewed(PlannedEndpointID.xgql317Web11) == nil)
    #expect(!ReviewedCommunityPublishingCatalog.photoVideoEnabled)
    for count in 0...5 {
      #expect(catalog.createPhotoVideo(browser: browser, mediaCount: count) == nil)
    }
    let text = try #require(catalog.create(browser: browser))
    #expect(text.endpoint.key.profileVersion == 5)
    #expect(throws: PublishingError.unavailable) { try text.payload(values(count: 2)) }
  }

  @Test func candidateMediaValuesValidateWithoutEnablingAnEndpoint() throws {
    for count in 2...4 {
      let supplied = values(count: count)
      try CommunityMediaRequest.validate(supplied, mediaCount: count)
      for extra in [
        "reply", "attachment_url", "batch_compose", "broadcast", "card_uri", "community_id",
      ] {
        var invalid = supplied
        invalid[extra] = .null
        #expect(throws: CommunityPostingError.unavailable) {
          try CommunityMediaRequest.validate(invalid, mediaCount: count)
        }
      }
      var invalid = supplied
      invalid["media"] = values(count: count == 4 ? 3 : 4)["media"]
      #expect(throws: CommunityPostingError.unavailable) {
        try CommunityMediaRequest.validate(invalid, mediaCount: count)
      }
    }
    for count in [0, 1, 5] {
      #expect(throws: CommunityPostingError.unavailable) {
        try CommunityMediaRequest.validate(values(count: count), mediaCount: count)
      }
    }
  }

  @Test func communityProfileRejectsMissingAudienceDuplicateIDsTagsSensitivityAndBlankText() throws
  {
    let valid = values(count: 2)
    let entities = try #require(valid["media"]?.at(["media_entities"]))
    var mutations: [[String: JSONValue]] = []
    for text in ["", "  \n", String(repeating: "界", count: 281)] {
      var changed = valid
      changed["tweet_text"] = .string(text)
      mutations.append(changed)
    }
    for audience: JSONValue in [
      .array([]), .array([.null]),
      .array([
        .object([
          "entity_id": .string("synthetic-community"), "group_id": .string("8"),
          "domain_id": .string("32"),
        ])
      ]),
    ] {
      var changed = valid
      changed["semantic_annotation_ids"] = audience
      mutations.append(changed)
    }
    for media: JSONValue in [
      .object([
        "media_entities": .array([
          .object(["media_id": .string("same"), "tagged_users": .array([])]),
          .object(["media_id": .string("same"), "tagged_users": .array([])]),
        ]), "possibly_sensitive": .bool(false),
      ]),
      .object([
        "media_entities": .array([
          .object([
            "media_id": .string("first"), "tagged_users": .array([.string("synthetic-user")]),
          ]),
          .object(["media_id": .string("second"), "tagged_users": .array([])]),
        ]), "possibly_sensitive": .bool(false),
      ]),
      .object(["media_entities": entities, "possibly_sensitive": .bool(true)]),
    ] {
      var changed = valid
      changed["media"] = media
      mutations.append(changed)
    }
    for changed in mutations {
      #expect(throws: CommunityPostingError.unavailable) {
        try CommunityMediaRequest.validate(changed, mediaCount: 2)
      }
    }
  }
}
