import Foundation
import RoostContracts
import RoostDomain
import RoostIdentity
import RoostNetworking
import Testing

@testable import RoostLive
@testable import RoostPlatform

struct CommunityJoinRequestConfirmationTests {
  private func response(
    type: String = "CommunityJoinRequest", community: String = "6001",
    role: String = "NonMember", policy: String = "RestrictedJoinRequestsRequireModeratorApproval",
    action: String = "CommunityJoinActionUnavailable", reason: String = "ViewerRequestPending"
  ) -> JSONValue {
    .object([
      "community_join_request_create": .object([
        "__typename": .string(type),
        "user_relationship": .object([
          "community_results": .object([
            "result": .object([
              "__typename": .string("Community"), "id_str": .string(community),
              "role": .string(role), "join_policy": .string(policy),
              "viewer_relation": .object(["moderation_state": .string("Default")]),
              "actions": .object([
                "join_action_result": .object([
                  "__typename": .string(action), "reason": .string(reason),
                ])
              ]),
            ])
          ])
        ]),
      ])
    ])
  }

  /// The community's join policy and action type beside a pending request are not needed.
  @Test func aPendingRequestConfirmsWhateverTheCommunityPolicyIsCalled() {
    let root = "community_join_request_create"
    for value in [response(policy: "Open"), response(action: "CommunityJoinAction")] {
      #expect(LiveCommunityMembership.confirmsJoinRequest(value, root: root, community: "6001"))
    }
  }

  @Test func onlyExplicitPendingForTheRequestedCommunityConfirms() {
    let root = "community_join_request_create"
    #expect(LiveCommunityMembership.confirmsJoinRequest(response(), root: root, community: "6001"))
    let invalid = [
      response(type: "Community"), response(community: "other"),
      response(role: "Member"), response(reason: "ViewerNotEligible"),
      response(reason: ""), JSONValue.object([:]),
    ]
    for value in invalid {
      #expect(!LiveCommunityMembership.confirmsJoinRequest(value, root: root, community: "6001"))
    }
  }

  @Test(arguments: ["request-web", "request-wrong-target", "request-not-pending", "request-error"])
  func recordedEnvelopeAndConfirmationAgree(name: String) async throws {
    let url = try #require(
      Bundle.module.url(
        forResource: name, withExtension: "json",
        subdirectory: "Fixtures/CommunityApproval"))
    let fixture = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
    #expect(fixture.at(["contractID"])?.stringValue == "RWEB-020")
    let payload = try #require(fixture.at(["payload"]))
    let record = try #require(EndpointRegistry.bundled.reviewed(.rweb020Web1))
    let decoded = try await ResponseDecoder.decode(
      NetworkResponse(
        url: #require(record.baseURL), status: 200, body: JSONEncoder().encode(payload)),
      mode: .cookie, revision: 1, graphQL: true)
    let data = try #require(decoded.data)
    let target =
      name == "request-web"
      ? try #require(
        data.at([
          "community_join_request_create", "user_relationship",
          "community_results", "result", "id_str",
        ])?.stringValue)
      : "synthetic-community-target"
    if name == "request-error" {
      #expect(
        decoded.error.serviceErrors == [
          ServiceError(
            code: 214,
            path: [.field("community_join_request_create")])
        ])
      // Data can echo pending while the envelope rejects the mutation. The pipeline test
      // exercises this same fixture through its service-error gate.
      #expect(
        LiveCommunityMembership.confirmsJoinRequest(
          data,
          root: "community_join_request_create", community: target))
    } else {
      #expect(decoded.error.serviceErrors.isEmpty)
      #expect(
        LiveCommunityMembership.confirmsJoinRequest(
          data,
          root: "community_join_request_create", community: target) == (name == "request-web"))
    }
  }

  @Test(arguments: ["", "I enjoy learning together.", "  Preserve\n答复原文  "])
  func reviewedRequestPreservesOptionalAnswerAndFullBody(answer: String) throws {
    let browser = try BrowserProfile(
      userAgent: "Synthetic", acceptLanguage: "en", source: .fallback)
    let record = try #require(EndpointRegistry.bundled.reviewed(.rweb020Web1))
    let profile = try #require(
      ReviewedCommunityMembershipCatalog().request(answer: answer, browser: browser))
    let payload = try profile.payload("6001")
    let encoded = try GraphQLEncoder.encode(
      url: profile.endpoint.baseURL, payload: payload, encoding: .postObject)
    let body = try #require(encoded.httpBody)
    let decoded = try JSONDecoder().decode(JSONValue.self, from: body)
    let object = try #require(decoded.objectValue)
    #expect(Set(object.keys) == ["variables", "features", "queryId"])
    #expect(object["queryId"]?.stringValue == record.operationID)
    #expect(
      object["variables"]?.objectValue == [
        "communityId": .string("6001"), "answer": .string(answer),
      ])
    #expect(object["features"]?.objectValue == record.features)
    #expect(profile.endpoint.retry.maximumAttempts == 1)
    #expect(!profile.endpoint.idempotent)
  }
}
