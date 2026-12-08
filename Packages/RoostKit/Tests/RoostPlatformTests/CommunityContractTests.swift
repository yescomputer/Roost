import Foundation
import RoostContracts
import RoostDomain
import RoostIdentity
import RoostNetworking
import RoostProtocol
import Testing

@testable import RoostLive
@testable import RoostPlatform

struct CommunityContractTests {
  private func fixture(_ name: String) throws -> JSONValue {
    let url = try #require(
      Bundle.module.url(
        forResource: name, withExtension: "json", subdirectory: "Fixtures/CommunityPosts"))
    return try #require(
      JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url)).at(["payload"]))
  }

  @Test func officialCreateAndFreshFocalDetailConfirmTheSameAuthorBodyAndCommunity() throws {
    let data = try #require(fixture("official-create").at(["data"]))
    let post = try CommunityPostIntent.acknowledgement(data)
    let tweet = try #require(data.at(["create_tweet", "tweet_results", "result"]))
    let id = try #require(tweet.at(["community_results", "result", "id_str"])?.stringValue)
    let owner = AccountRef(
      id: AccountID(
        userID: try #require(tweet.at(["core", "user_results", "result", "rest_id"])?.stringValue)),
      sessionGeneration: 1)
    let text = try #require(tweet.at(["legacy", "full_text"])?.stringValue)
    let target = CommunityDraftTarget(id: id, name: "Synthetic community", broadcast: true)
    let detailData = try #require(fixture("official-detail").at(["data"]))
    let detail = try ThreadPostDetail.decode(
      detailData, timelinePath: ["threaded_conversation_with_injections_v2"], post: post)
    #expect(
      CommunityPostIntent.matches(detail, post: post, text: text, target: target, owner: owner))
    #expect(
      !CommunityPostIntent.matches(
        detail, post: post, text: "Other text", target: target, owner: owner))
    #expect(
      !CommunityPostIntent.matches(
        detail, post: post, text: text,
        target: CommunityDraftTarget(id: "other-community", name: target.name, broadcast: true),
        owner: owner))
    #expect(
      !CommunityPostIntent.matches(
        detail, post: post, text: text, target: target,
        owner: AccountRef(id: AccountID(userID: "other-author"), sessionGeneration: 1)))
    for community in [
      JSONValue.null,
      .object([
        "result": .object(["__typename": .string("CommunityUnavailable"), "id_str": .string(id)])
      ]),
      .object([
        "result": .object([
          "__typename": .string("Community"), "id_str": .string("other-community"),
        ])
      ]),
    ] {
      let changed = replacingFocalCommunity(detailData, post: post, value: community)
      let unconfirmed = try ThreadPostDetail.decode(
        changed, timelinePath: ["threaded_conversation_with_injections_v2"], post: post)
      #expect(
        !CommunityPostIntent.matches(
          unconfirmed, post: post, text: text, target: target, owner: owner))
    }
  }

  private func replacingFocalCommunity(
    _ value: JSONValue, post: PostIdentity, value replacement: JSONValue
  )
    -> JSONValue
  {
    switch value {
    case .array(let values):
      return .array(values.map { replacingFocalCommunity($0, post: post, value: replacement) })
    case .object(var fields):
      if fields["__typename"] == .string("Tweet"), fields["rest_id"] == .string(post.postID) {
        fields["community_results"] = replacement
        return .object(fields)
      }
      return .object(
        fields.mapValues { replacingFocalCommunity($0, post: post, value: replacement) })
    default: return value
    }
  }

  @Test func memberHeaderAndNonMemberHeaderKeepRulesAndDoNotInventPostingPermission() throws {
    let member = try #require(fixture("member-header").at(["data"]))
    let id = try #require(member.at(["communityResults", "result", "id_str"])?.stringValue)
    let owner = AccountID(userID: "synthetic-viewer")
    let summary = try CommunityPostingProtocol.community(member, requestedID: id, owner: owner)
    #expect(summary.membershipStatus == .member && summary.rules?.count == 3)
    #expect(CommunityPostingProtocol.membershipIsConfirmed(member))
    #expect(member.at(["communityResults", "result", "canPost"]) == nil)
    let nonmember = try #require(fixture("nonmember-header").at(["data"]))
    #expect(!CommunityPostingProtocol.membershipIsConfirmed(nonmember))
    #expect(
      try CommunityPostingProtocol.community(nonmember, requestedID: id, owner: owner)
        .membershipStatus == .nonMember)
    #expect(throws: NormalizationError.unexpectedIdentity) {
      try CommunityPostingProtocol.community(member, requestedID: "other-community", owner: owner)
    }
  }

  /// Moderators and admins post like members (an admin's header has no leave action), and a
  /// community without rules omits them.
  @Test(arguments: ["Moderator", "Admin"])
  func moderatorsAndAdminsAreMembersAndRulesAreOptional(_ role: String) throws {
    var header = try #require(fixture("member-header").at(["data"]))
    let id = try #require(header.at(["communityResults", "result", "id_str"])?.stringValue)
    let result = ["communityResults", "result"]
    header = setting(result + ["role"], to: .string(role), in: header)
    header = setting(
      result + ["actions", "leave_action_result"],
      to: .object(["__typename": .string("CommunityLeaveActionUnavailable")]), in: header)
    header = setting(result + ["rules"], to: nil, in: header)
    #expect(CommunityPostingProtocol.membershipIsConfirmed(header))
    let summary = try CommunityPostingProtocol.community(
      header, requestedID: id, owner: AccountID(userID: "synthetic-viewer"))
    #expect(summary.id == id && (summary.rules ?? []).isEmpty)
  }

  private func setting(_ path: [String], to replacement: JSONValue?, in value: JSONValue)
    -> JSONValue
  {
    guard let key = path.first, case .object(var object) = value else { return value }
    if path.count == 1 {
      object[key] = replacement
    } else if let child = object[key] {
      object[key] = setting(Array(path.dropFirst()), to: replacement, in: child)
    }
    return .object(object)
  }

  @Test func distinctCommunityProfileKeepsObservedAudienceAndRejectsOtherCompositions() throws {
    let browser = try BrowserProfile(
      userAgent: "SYNTHETIC-WebKit/1", acceptLanguage: "en", source: .runtime)
    let profile = try #require(ReviewedCommunityPublishingCatalog().create(browser: browser))
    #expect(profile.endpoint.key.profileVersion == 5)
    #expect(ReviewedPublishingCatalog().create(browser: browser)?.endpoint.key.profileVersion == 1)
    let annotations: JSONValue = .array([
      .object([
        "domain_id": .string("31"), "group_id": .string("8"),
        "entity_id": .string("opaque-community"),
      ])
    ])
    let values: [String: JSONValue] = [
      "tweet_text": .string("A preview. 🐦"), "semantic_annotation_ids": annotations,
    ]
    let request = try GraphQLEncoder.encode(
      url: profile.endpoint.baseURL, payload: profile.payload(values), encoding: .postObject)
    let body = try JSONDecoder().decode(JSONValue.self, from: #require(request.httpBody))
    #expect(body.at(["variables", "broadcast"]) == .bool(true))
    #expect(body.at(["variables", "disallowed_reply_options"]) == .null)
    #expect(body.at(["variables", "media", "media_entities"]) == .array([]))
    #expect(body.at(["variables", "semantic_annotation_options", "source"]) == .string("Profile"))
    #expect(body.at(["variables", "semantic_annotation_ids"]) == annotations)
    for addition in ["media", "card_uri", "reply", "attachment_url", "broadcast", "community_id"] {
      var unsupported = values
      unsupported[addition] = .null
      #expect(throws: PublishingError.unavailable) { try profile.payload(unsupported) }
    }
    for invalid: JSONValue in [
      .array([]), .array([.null]), .array([.object(["entity_id": .string("opaque-community")])]),
      .array([
        .object([
          "domain_id": .string("32"), "group_id": .string("8"),
          "entity_id": .string("opaque-community"),
        ])
      ]),
      .array([
        .object(["domain_id": .string("31"), "group_id": .string("8"), "entity_id": .string("")])
      ]),
    ] {
      #expect(throws: PublishingError.unavailable) {
        try profile.payload([
          "tweet_text": .string("A preview."), "semantic_annotation_ids": invalid,
        ])
      }
    }
    #expect(
      !CommunityDraftTarget(id: "opaque-community", name: "Same name", broadcast: false).isValid)
  }

  @Test func missingIdentityAndHTTP200BusinessRefusalDoNotConfirmACommunityPost() throws {
    for name in ["missing-id", "rejected"] {
      let answer = try fixture(name)
      #expect(throws: PublishingError.rejected) {
        try CommunityPostIntent.acknowledgement(answer.at(["data"]) ?? answer)
      }
    }
  }
}
