import Foundation
import RoostContracts
import RoostDomain
import RoostIdentity
import RoostNetworking
import RoostProtocol
import Testing

@testable import RoostLive
@testable import RoostPlatform
@testable import RoostSynthetic

struct MixedMediaContractTests {
  private func fixture(_ name: String) throws -> JSONValue {
    let url = try #require(
      Bundle.module.url(
        forResource: name, withExtension: "json", subdirectory: "Fixtures/MixedMedia"))
    let wrapper = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
    return try #require(wrapper.at(["payload"]))
  }
  @Test func officialCreateAndIndependentDetailHaveSameOrderedIdentitiesKindsAndPhotoDescription()
    throws
  {
    let creation = try fixture("official-create")
    let data = try #require(creation.at(["data"]))
    let post = try LivePostPublisher.confirmPhotoVideoAcknowledgement(data)
    let detail = try ThreadPostDetail.decode(
      try #require(fixture("official-detail").at(["data"])),
      timelinePath: ["threaded_conversation_with_injections_v2"], post: post)
    let result = try #require(data.at(["create_tweet", "tweet_results", "result"]))
    let tweet = result.at(["tweet"]) ?? result
    let media = try #require(tweet.at(["legacy", "extended_entities", "media"])?.arrayValue)
    let expected = try media.map { value in
      let type = try #require(value.at(["type"])?.stringValue)
      return PostMediaEvidence(
        id: try #require(value.at(["id_str"])?.stringValue),
        kind: try #require(PostMediaEvidence.Kind(rawValue: type)),
        altText: value.at(["ext_alt_text"])?.stringValue)
    }
    #expect(detail.mediaEvidence == expected && detail.mediaIDs == expected.map(\.id))
    #expect(expected.map(\.kind) == [.video, .photo])
    #expect(expected[0].altText == nil && expected[1].altText == "[redacted]")
    #expect(
      detail.author.userID == tweet.at(["core", "user_results", "result", "rest_id"])?.stringValue)
    #expect(detail.parent == nil && detail.conversation == post)
    for name in ["missing-id", "rejected"] {
      let response = try fixture(name)
      #expect(throws: PublishingError.rejected) {
        try LivePostPublisher.confirmPhotoVideoAcknowledgement(response.at(["data"]) ?? response)
      }
    }
  }
  @Test func nativeCreateDataRootAndFreshDetailKeepPhotoFirstAndItsDescription() throws {
    let data = try #require(fixture("native-create").at(["data"]))
    let post = try LivePostPublisher.confirmPhotoVideoAcknowledgement(data)
    let detail = try ThreadPostDetail.decode(
      try #require(fixture("native-detail").at(["data"])),
      timelinePath: ["threaded_conversation_with_injections_v2"], post: post)
    let result = try #require(data.at(["create_tweet", "tweet_results", "result"]))
    let tweet = result.at(["tweet"]) ?? result
    let media = try #require(tweet.at(["legacy", "extended_entities", "media"])?.arrayValue)
    let expected = try media.map { value in
      let type = try #require(value.at(["type"])?.stringValue)
      return PostMediaEvidence(
        id: try #require(value.at(["id_str"])?.stringValue),
        kind: try #require(PostMediaEvidence.Kind(rawValue: type)),
        altText: value.at(["ext_alt_text"])?.stringValue)
    }
    #expect(expected.map(\.kind) == [.photo, .video])
    #expect(expected[0].altText == "[redacted]" && expected[1].altText == nil)
    #expect(detail.mediaEvidence == expected && detail.mediaIDs == expected.map(\.id))
    #expect(
      detail.author.userID == tweet.at(["core", "user_results", "result", "rest_id"])?.stringValue)
    #expect(detail.parent == nil && detail.replyAuthor == nil && detail.conversation == post)
  }
  @Test func distinctProfileKeepsOnlyObservedDynamicVariablesAndOrderedMedia() throws {
    let browser = try BrowserProfile(
      userAgent: "SYNTHETIC-WebKit/1", acceptLanguage: "en", source: .runtime)
    let profile = try #require(ReviewedPublishingCatalog().createPhotoVideo(browser: browser))
    let record = try #require(EndpointRegistry.bundled.reviewed(.xgql317Web4))
    #expect(profile.endpoint.key == record.key && profile.endpoint.key.profileVersion == 4)
    #expect(ReviewedPublishingCatalog().create(browser: browser)?.endpoint.key.profileVersion == 1)
    #expect(Set(record.requestVariables) == ["tweet_text", "media"])
    let media: JSONValue = .object([
      "media_entities": .array([
        .object(["media_id": .string("synthetic-photo"), "tagged_users": .array([])]),
        .object(["media_id": .string("synthetic-video"), "tagged_users": .array([])]),
      ]), "possibly_sensitive": .bool(false),
    ])
    let request = try GraphQLEncoder.encode(
      url: profile.endpoint.baseURL,
      payload: profile.payload(["tweet_text": .string("Synthetic"), "media": media]),
      encoding: .postObject)
    let body = try JSONDecoder().decode(JSONValue.self, from: #require(request.httpBody))
    #expect(body.at(["variables", "media"]) == media)
    #expect(
      body.at(["variables", "semantic_annotation_options", "source"]) == .string("UniversalLink"))
    #expect(body.at(["features"]) == record.features.map(JSONValue.object))
    #expect(body.at(["queryId"]) == record.operationID.map(JSONValue.string))
    for key in ["reply", "attachment_url", "card_uri"] {
      #expect(throws: (any Error).self) {
        try profile.payload([
          "tweet_text": .string("Synthetic"), "media": media, key: .string("synthetic"),
        ])
      }
    }
  }
  @Test(arguments: ["official-three-create", "official-four-create"])
  func extendedOfficialCreateMatchesFreshDetailWithoutReordering(createName: String) throws {
    let three = createName == "official-three-create"
    let detailName = three ? "official-three-detail" : "official-four-detail"
    let data = try #require(fixture(createName).at(["data"]))
    let post = try LivePostPublisher.confirmPhotoVideoAcknowledgement(data)
    let detailPayload = try fixture(detailName)
    let detail = try ThreadPostDetail.decode(
      detailPayload.at(["data"]) ?? detailPayload,
      timelinePath: ["threaded_conversation_with_injections_v2"], post: post)
    let result = try #require(data.at(["create_tweet", "tweet_results", "result"]))
    let tweet = result.at(["tweet"]) ?? result
    let wireMedia = try #require(tweet.at(["legacy", "extended_entities", "media"])?.arrayValue)
    let media = try wireMedia.map { value in
      let type = try #require(value.at(["type"])?.stringValue)
      return PostMediaEvidence(
        id: try #require(value.at(["id_str"])?.stringValue),
        kind: try #require(
          PostMediaEvidence.Kind(rawValue: type)),
        altText: value.at(["ext_alt_text"])?.stringValue)
    }
    #expect(media.count == (three ? 3 : 4))
    #expect(Set(media.map(\.id)).count == media.count)
    #expect(
      media.map(\.kind)
        == (three ? [.photo, .video, .photo] : [.video, .photo, .photo, .photo]))
    #expect(media.allSatisfy { $0.altText == nil })
    #expect(detail.mediaEvidence == media && detail.mediaIDs == media.map(\.id))
    #expect(
      detail.author.userID == tweet.at(["core", "user_results", "result", "rest_id"])?.stringValue)
    #expect(detail.parent == nil && detail.replyAuthor == nil && detail.conversation == post)
    #expect(MixedMediaIntent.supported(media))
    #expect(!MixedMediaIntent.supported([media[0], media[0]] + Array(media.dropFirst(2))))
  }

  @Test(arguments: ["native-three-create", "native-four-create"])
  func expandedNativeCreationKeepsEveryPhotoDescriptionInFreshDetail(createName: String) throws {
    let three = createName == "native-three-create"
    let detailName = three ? "native-three-detail" : "native-four-detail"
    let data = try fixture(createName)
    let post = try LivePostPublisher.confirmPhotoVideoAcknowledgement(data)
    let detail = try ThreadPostDetail.decode(
      try fixture(detailName),
      timelinePath: ["threaded_conversation_with_injections_v2"], post: post)
    let result = try #require(data.at(["create_tweet", "tweet_results", "result"]))
    let tweet = result.at(["tweet"]) ?? result
    let values = try #require(tweet.at(["legacy", "extended_entities", "media"])?.arrayValue)
    let media = try values.map { value in
      let type = try #require(value.at(["type"])?.stringValue)
      return PostMediaEvidence(
        id: try #require(value.at(["id_str"])?.stringValue),
        kind: try #require(PostMediaEvidence.Kind(rawValue: type)),
        altText: value.at(["ext_alt_text"])?.stringValue)
    }
    #expect(media.count == (three ? 3 : 4) && Set(media.map(\.id)).count == media.count)
    #expect(media.filter { $0.kind == .photo }.allSatisfy { $0.altText == "[redacted]" })
    #expect(media.filter { $0.kind == .video }.allSatisfy { $0.altText == nil })
    #expect(MixedMediaIntent.supported(media))
    #expect(detail.mediaEvidence == media && detail.mediaIDs == media.map(\.id))
    #expect(
      detail.author.userID == tweet.at(["core", "user_results", "result", "rest_id"])?.stringValue)
    #expect(detail.parent == nil && detail.replyAuthor == nil && detail.conversation == post)
  }

  @Test func extendedProfileIsSeparateFromPairAndCommunityAndRejectsOtherCounts() throws {
    let browser = try BrowserProfile(
      userAgent: "SYNTHETIC-WebKit/1", acceptLanguage: "en", source: .runtime)
    let catalog = ReviewedPublishingCatalog()
    for count in [3, 4] {
      let profile = try #require(catalog.createPhotoVideo(browser: browser, mediaCount: count))
      let record = try #require(EndpointRegistry.bundled.reviewed(.xgql317Web6))
      #expect(profile.endpoint.key == record.key && record.key.profileVersion == 6)
      #expect(Set(record.requestVariables) == ["tweet_text", "media"])
      #expect(try record.variables()["semantic_annotation_ids"] == .array([]))
      #expect(try record.variables()["broadcast"] == nil)
      let media: JSONValue = .object([
        "media_entities": .array([]), "possibly_sensitive": .bool(false),
      ])
      let request = try GraphQLEncoder.encode(
        url: profile.endpoint.baseURL,
        payload: profile.payload(["tweet_text": .string("Synthetic"), "media": media]),
        encoding: .postObject)
      let body = try JSONDecoder().decode(JSONValue.self, from: #require(request.httpBody))
      #expect(body.at(["features"]) == record.features.map(JSONValue.object))
    }
    #expect(
      catalog.createPhotoVideo(browser: browser, mediaCount: 2)?.endpoint.key.profileVersion == 4)
    for count in [0, 1, 5, 6] {
      #expect(catalog.createPhotoVideo(browser: browser, mediaCount: count) == nil)
    }
    let community = try #require(EndpointRegistry.bundled.reviewed(.xgql317Web5))
    #expect(try community.variables()["broadcast"] == .bool(true))
    #expect(Set(community.requestVariables) == ["tweet_text", "semantic_annotation_ids"])
  }

  @Test func independentDecoderRejectsWrongOrderTypeALTAuthorBodyAndTopology() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let ledger = try SyntheticThreadPosts(root: root)
    let owner = AccountRef(id: AccountID(userID: "synthetic-mixed"), sessionGeneration: 1)
    let media = [
      PostMediaEvidence(id: "synthetic-media-video", kind: .video),
      PostMediaEvidence(id: "synthetic-media-photo", kind: .photo, altText: "A blue scene. 🐦"),
    ]
    let post = try await ledger.createPhotoVideo(text: "A view 🐦", media: media, owner: owner)
    let cold = try SyntheticThreadPosts(root: root)
    let detail = try await cold.detail(post, owner: owner)
    let author = UserIdentity(userID: owner.id.userID)
    #expect(
      MixedMediaIntent.matches(detail, post: post, text: "A view 🐦", media: media, author: author))
    for changed in [
      Array(media.reversed()), [media[0]],
      [media[0], PostMediaEvidence(id: media[1].id, kind: .photo, altText: "Other")],
      [media[0], PostMediaEvidence(id: media[1].id, kind: .video)],
      [
        media[0],
        PostMediaEvidence(id: "synthetic-media-other", kind: .photo, altText: media[1].altText),
      ],
    ] {
      #expect(
        !MixedMediaIntent.matches(
          detail, post: post, text: "A view 🐦", media: changed, author: author))
    }
    #expect(
      !MixedMediaIntent.matches(detail, post: post, text: "Different", media: media, author: author)
    )
    #expect(
      !MixedMediaIntent.matches(
        detail, post: post, text: "A view 🐦", media: media,
        author: UserIdentity(userID: "synthetic-other")))
    #expect(
      !MixedMediaIntent.matches(
        detail, post: PostIdentity(postID: "synthetic-other"), text: "A view 🐦", media: media,
        author: author))
  }

  @Test func identicalBodyAndAttachmentsCannotConfirmAnUnknownOrQuotedNewPost() throws {
    let data = try #require(fixture("official-detail").at(["data"]))
    let creation = try #require(fixture("official-create").at(["data"]))
    let post = try LivePostPublisher.confirmPhotoVideoAcknowledgement(creation)
    func changingMarker(_ value: JSONValue, quoted: Bool?) -> JSONValue {
      switch value {
      case .array(let values): return .array(values.map { changingMarker($0, quoted: quoted) })
      case .object(var fields):
        if fields["rest_id"] == .string(post.postID),
          case .object(var legacy) = fields["legacy"]
        {
          // Redacted fixture strings no longer retain wire entity indices. Use a coherent
          // synthetic body so the positive control checks every other confirmation condition.
          legacy["full_text"] = .string("A view 🐦")
          legacy["entities"] = .object(["urls": .array([]), "media": .array([])])
          if quoted == true {
            legacy["is_quote_status"] = .bool(true)
            legacy["quoted_status_id_str"] = .string("synthetic-other-target")
          } else if quoted == false {
            legacy.removeValue(forKey: "is_quote_status")
          }
          fields["legacy"] = .object(legacy)
          return .object(fields)
        }
        return .object(fields.mapValues { changingMarker($0, quoted: quoted) })
      default: return value
      }
    }
    let detail = try ThreadPostDetail.decode(
      changingMarker(data, quoted: nil),
      timelinePath: ["threaded_conversation_with_injections_v2"], post: post)
    let media = try #require(detail.mediaEvidence)
    #expect(detail.quoteEvidence == .null)
    #expect(
      MixedMediaIntent.matches(
        detail, post: post, text: detail.text, media: media, author: detail.author))
    for quoted in [false, true] {
      let changed = try ThreadPostDetail.decode(
        changingMarker(data, quoted: quoted),
        timelinePath: ["threaded_conversation_with_injections_v2"], post: post)
      #expect(changed.mediaEvidence == media && changed.text == detail.text)
      #expect(changed.parent == nil && changed.conversation == post)
      #expect(
        !MixedMediaIntent.matches(
          changed, post: post, text: detail.text, media: media, author: detail.author))
    }
  }
  @Test(arguments: [
    "quote-two-own-create", "quote-three-create", "quote-four-create",
    "quote-two-foreign-detail-entry-create", "quote-two-foreign-profile-create",
    "self-reply-two-create", "self-reply-three-create", "self-reply-four-create",
  ])
  func observedTargetedCreationKeepsExactMediaAndQuoteOrReplyEvidence(name: String) throws {
    let data = try #require(fixture(name).at(["data"]))
    let post = try LivePostPublisher.confirmPhotoVideoAcknowledgement(data)
    let detail = try ThreadPostDetail.decode(
      try fixture(name.replacingOccurrences(of: "-create", with: "-detail")),
      timelinePath: ["threaded_conversation_with_injections_v2"], post: post)
    let tweet = try #require(data.at(["create_tweet", "tweet_results", "result"]))
    let actual = tweet.at(["tweet"]) ?? tweet
    let legacy = try #require(actual.at(["legacy"]))
    let values = try #require(legacy.at(["extended_entities", "media"])?.arrayValue)
    let media = try values.map { value in
      let type = try #require(value.at(["type"])?.stringValue)
      return PostMediaEvidence(
        id: try #require(value.at(["id_str"])?.stringValue),
        kind: try #require(
          PostMediaEvidence.Kind(rawValue: type)),
        altText: value.at(["ext_alt_text"])?.stringValue)
    }
    let count = name.contains("-two") ? 2 : name.contains("-three") ? 3 : 4
    #expect(media.count == count && MixedMediaIntent.supported(media))
    #expect(media.filter { $0.kind == .photo }.allSatisfy { $0.altText == "[redacted]" })
    #expect(media.filter { $0.kind == .video }.allSatisfy { $0.altText == nil })
    #expect(detail.mediaEvidence == media && detail.mediaIDs == media.map(\.id))
    #expect(detail.author.userID == legacy.at(["user_id_str"])?.stringValue)
    if name.hasPrefix("quote") {
      let target = PostIdentity(
        postID: try #require(legacy.at(["quoted_status_id_str"])?.stringValue))
      #expect(detail.quoteEvidence == .value(target))
      #expect(detail.parent == nil && detail.replyAuthor == nil && detail.conversation == post)
      if name.hasPrefix("quote-two-foreign-") {
        let result = try #require(actual.at(["quoted_status_result", "result"]))
        let quoted = result.at(["tweet"]) ?? result
        let quotedAuthor = try #require(quoted.at(["core", "user_results", "result", "rest_id"]))
        #expect(quotedAuthor != .string(detail.author.userID))
      }
    } else {
      #expect(detail.quoteEvidence == .null)
      #expect(detail.parent?.postID == legacy.at(["in_reply_to_status_id_str"])?.stringValue)
      #expect(detail.replyAuthor?.userID == legacy.at(["in_reply_to_user_id_str"])?.stringValue)
      #expect(detail.conversation.postID == legacy.at(["conversation_id_str"])?.stringValue)
    }
  }

  @Test(arguments: [false, true])
  func targetSpecificProfilesKeepObservedFixedFieldsAndRejectCrossEntryVariables(quote: Bool) throws
  {
    let browser = try BrowserProfile(
      userAgent: "SYNTHETIC-WebKit/1", acceptLanguage: "en", source: .runtime)
    let target = PostIdentity(postID: "synthetic-parent")
    let id: EndpointID = quote ? .xgql317Web7 : .xgql317Web8
    let record = try #require(EndpointRegistry.bundled.reviewed(id))
    for count in 2...4 {
      let profile = try #require(
        ReviewedPublishingCatalog().createPhotoVideo(
          browser: browser,
          target: quote ? .quote(target) : .reply(target), mediaCount: count))
      #expect(profile.endpoint.key == record.key)
      #expect(
        Set(record.requestVariables)
          == Set(["tweet_text", "media", quote ? "attachment_url" : "reply"]))
      let fixed = try record.variables()
      #expect(fixed["semantic_annotation_options"] == .object(["source": .string("Profile")]))
      #expect(fixed["semantic_annotation_ids"] == .array([]))
      #expect(fixed["disallowed_reply_options"] == .null)
      #expect(fixed["batch_compose"] == (quote ? nil : .string("BatchSubsequent")))
      #expect(record.fieldToggles == nil)
      let values: [String: JSONValue] = [
        "tweet_text": .string("Synthetic"),
        "media": .object(["media_entities": .array([]), "possibly_sensitive": .bool(false)]),
        quote ? "attachment_url" : "reply": quote
          ? .string("https://x.com/synthetic/status/synthetic-parent")
          : .object([
            "in_reply_to_tweet_id": .string(target.postID), "exclude_reply_user_ids": .array([]),
          ]),
      ]
      let request = try GraphQLEncoder.encode(
        url: profile.endpoint.baseURL, payload: profile.payload(values), encoding: .postObject)
      let body = try JSONDecoder().decode(JSONValue.self, from: #require(request.httpBody))
      #expect(body.at(["features"]) == record.features.map(JSONValue.object))
      var wrong = values
      wrong[quote ? "reply" : "attachment_url"] = .string("synthetic")
      #expect(throws: (any Error).self) { try profile.payload(wrong) }
    }
    #expect(
      ReviewedPublishingCatalog().createPhotoVideo(
        browser: browser,
        target: .quote(target), mediaCount: 1) == nil)
  }

  @Test(arguments: [false, true], [2, 3, 4])
  func coherentIntentRejectsWrongDestinationParentQuoteAuthorOrText(quote: Bool, count: Int)
    async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let ledger = try SyntheticThreadPosts(root: root)
    let owner = AccountRef(id: AccountID(userID: "synthetic-targeted"), sessionGeneration: 1)
    let parent = try await ledger.createThreadItem(
      text: "Parent 🐦", target: .newPost, mediaIDs: [], owner: owner)
    let parentDetail = try await ledger.detail(parent, owner: owner)
    let target: DraftTarget = quote ? .quote(parent) : .reply(parent)
    let media =
      [PostMediaEvidence(id: "synthetic-media-video", kind: .video)]
      + (1..<count).map {
        PostMediaEvidence(id: "synthetic-media-photo-\($0)", kind: .photo, altText: "Photo \($0) 🐦")
      }
    let post = try await ledger.createPhotoVideo(
      text: "A scene 🐦", target: target, media: media, owner: owner)
    let cold = try SyntheticThreadPosts(root: root)
    let detail = try await cold.detail(post, owner: owner)
    let author = UserIdentity(userID: owner.id.userID)
    #expect(
      MixedMediaIntent.matches(
        detail, post: post, target: target, text: "A scene 🐦", media: media,
        author: author, parent: parentDetail))
    for wrong in [
      DraftTarget.newPost, quote ? .reply(parent) : .quote(parent),
      quote ? .quote(PostIdentity(postID: "other")) : .reply(PostIdentity(postID: "other")),
    ] {
      #expect(
        !MixedMediaIntent.matches(
          detail, post: post, target: wrong, text: "A scene 🐦", media: media,
          author: author, parent: parentDetail))
    }
    #expect(
      !MixedMediaIntent.matches(
        detail, post: post, target: target, text: "Other", media: media,
        author: author, parent: parentDetail))
    #expect(
      !MixedMediaIntent.matches(
        detail, post: post, target: target, text: "A scene 🐦", media: Array(media.reversed()),
        author: author, parent: parentDetail))
    #expect(
      !MixedMediaIntent.matches(
        detail, post: post, target: target, text: "A scene 🐦", media: media,
        author: UserIdentity(userID: "other"), parent: parentDetail))
    if !quote {
      #expect(
        !MixedMediaIntent.matches(
          detail, post: post, target: target, text: "A scene 🐦", media: media, author: author))
    }
  }

  @Test func foreignParentCanOnlyAuthorizeAQuoteAndCommunityParentsStayClosed() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let ledger = try SyntheticThreadPosts(root: root)
    let foreign = AccountRef(id: AccountID(userID: "synthetic-foreign"), sessionGeneration: 1)
    let post = try await ledger.createThreadItem(
      text: "A foreign post", target: .newPost, mediaIDs: [], owner: foreign)
    let detail = try await ledger.detail(post, owner: foreign)
    let current = UserIdentity(userID: "synthetic-current")
    #expect(MixedMediaIntent.acceptsParent(detail, target: .quote(post), author: current))
    #expect(!MixedMediaIntent.acceptsParent(detail, target: .reply(post), author: current))
    #expect(
      !MixedMediaIntent.acceptsParent(
        detail, target: .quote(PostIdentity(postID: "wrong")), author: current))
    let target = CommunityDraftTarget(id: "synthetic-community", name: "Community", broadcast: true)
    let community = try await ledger.createCommunity(
      text: "A community post", target: target, owner: foreign)
    let communityDetail = try await ledger.detail(community, owner: foreign)
    #expect(
      !MixedMediaIntent.acceptsParent(communityDetail, target: .quote(community), author: current))
    #expect(
      !MixedMediaIntent.acceptsParent(
        communityDetail, target: .reply(community), author: UserIdentity(userID: foreign.id.userID))
    )
  }

}
