import Foundation
import RoostContracts
public import RoostDomain
public import RoostIdentity
public import RoostNetworking
import RoostPlatform

/// A reviewed description of JoinCommunity, LeaveCommunity or RequestToJoinCommunity.
public struct CommunityMembershipRequestProfile: Sendable {
  public let endpoint: PipelineEndpoint
  public let bearer: TimelineBearer
  public let transactionIDs: Bool
  public let requestHeaders: [String: String]
  /// Where the answer carries the community.
  public let root: String
  public let payload: @Sendable (_ community: String) throws -> GraphQLPayload
}

/// Community membership as `Contracts/reviewed.json` describes it (observed 2026-09-29).
public struct ReviewedCommunityMembershipCatalog: Sendable {
  public init() {}

  public func member(_ desired: Bool, browser: BrowserProfile)
    -> CommunityMembershipRequestProfile?
  {
    let contract = desired ? "RWEB-016" : "RWEB-017"
    return try? Self.profile(
      EndpointRegistry.bundled.reviewed.first {
        $0.contractID == contract && $0.channel == .web && $0.method == "POST"
      }, browser: browser)
  }

  public func request(answer: String, browser: BrowserProfile)
    -> CommunityMembershipRequestProfile?
  {
    guard
      let record = EndpointRegistry.bundled.reviewed.first(where: {
        $0.contractID == "RWEB-020" && $0.channel == .web && $0.profileVersion == 1
      }), record.operationName == "RequestToJoinCommunity",
      record.method == "POST", record.bearer == .webClient,
      record.requestVariables == ["communityId", "answer"],
      record.requiredRoots == ["community_join_request_create"],
      record.bodyFields == ["queryId"], (try? record.variables()) == [:],
      record.features == [
        "profile_label_improvements_pcf_label_in_post_enabled": .bool(true),
        "responsive_web_graphql_timeline_navigation_enabled": .bool(true),
        "responsive_web_profile_redirect_enabled": .bool(true),
        "rweb_tipjar_consumption_enabled": .bool(false),
        "verified_phone_label_enabled": .bool(false),
      ]
    else { return nil }
    return try? Self.profile(record, browser: browser, answer: answer)
  }

  static func profile(_ record: ReviewedEndpoint?, browser: BrowserProfile, answer: String? = nil)
    throws
    -> CommunityMembershipRequestProfile?
  {
    guard let record, record.response == .json, record.operationID != nil,
      record.encoding == .postObject,
      record.requestVariables == (answer == nil ? ["communityId"] : ["communityId", "answer"]),
      record.requiredRoots.count == 1, let root = record.requiredRoots.first,
      let url = record.baseURL
    else { return nil }
    return CommunityMembershipRequestProfile(
      endpoint: try record.writeEndpoint(
        url: url, browser: browser, graphQL: true, maximumBytes: 1024 * 1024,
        timeout: "web-graphql-write"),
      bearer: record.bearer == .webClient ? .webClient : .none,
      transactionIDs: record.transactionID == .required,
      requestHeaders: record.contentTypeHeader, root: root,
      payload: { community in
        try record.graphQLPayload(
          adding: answer.map { ["communityId": .string(community), "answer": .string($0)] }
            ?? ["communityId": .string(community)])
      })
  }
}

/// Community membership through the account's request context, sent once. A change is
/// confirmed only when X answers with the community asked for, with the viewer's role the
/// change asked for (the observed `Member` or `NonMember`). Approval requests instead require
/// the server's explicit pending action and the reviewed restricted join policy.
public struct LiveCommunityMembership: CommunityMembershipChanging {
  private let sender: LiveRequestSender
  private let catalog: ReviewedCommunityMembershipCatalog?
  private let challenges: ChallengeCoordinator

  public init(
    context: LiveRequestContext,
    catalog: ReviewedCommunityMembershipCatalog?
  ) {
    sender = context.sender
    self.catalog = catalog
    self.challenges = context.challenges
  }

  public var requestsAvailable: Bool {
    guard
      let browser = try? BrowserProfile(
        userAgent: "Roost-Capability", acceptLanguage: "en", source: .fallback),
      let profile = catalog?.request(answer: "", browser: browser)
    else { return false }
    return sender.permits(
      profile.endpoint, bearer: profile.bearer, transactionIDs: profile.transactionIDs)
  }

  public func requestToJoin(answer: String, community: String, owner: AccountRef) async throws {
    try await change(true, community: community, owner: owner, requestingApproval: true) {
      $0.request(answer: answer, browser: $1)
    }
  }

  /// The request names the community it was made for; the community's policy and action
  /// details beside it are not required, but a stated role or reason must still be a pending
  /// request.
  static func confirmsJoinRequest(_ data: JSONValue, root: String, community: String) -> Bool {
    let result = [root, "user_relationship", "community_results", "result"]
    let role = data.at(result + ["role"])?.stringValue
    let reason = data.at(result + ["actions", "join_action_result", "reason"])?.stringValue
    return data.at([root, "__typename"])?.stringValue == "CommunityJoinRequest"
      && data.at(result + ["id_str"])?.stringValue == community
      && (role == nil || role == "NonMember")
      && (reason == nil || reason == "ViewerRequestPending")
  }

  public func setMember(_ desired: Bool, community: String, owner: AccountRef) async throws {
    try await change(desired, community: community, owner: owner) {
      $0.member(desired, browser: $1)
    }
  }

  private func change(
    _ desired: Bool, community: String, owner: AccountRef, requestingApproval: Bool = false,
    pick: (ReviewedCommunityMembershipCatalog, BrowserProfile) -> CommunityMembershipRequestProfile?
  ) async throws {
    guard !community.isEmpty, let catalog,
      let browser = await sender.service.browserProfile(for: owner),
      let profile = pick(catalog, browser),
      sender.permits(
        profile.endpoint, bearer: profile.bearer, transactionIDs: profile.transactionIDs)
    else { throw PublishingError.unavailable }
    let endpoint = profile.endpoint
    let payload = try profile.payload(community)
    let headers = profile.requestHeaders
    let root = profile.root
    try await sender.send(
      endpoint, bearer: profile.bearer, transactionIDs: profile.transactionIDs, owner: owner,
      browser: browser, challengePolicy: .stopWithoutReplay,
      record: {
        record(
          desired, endpoint: endpoint, requestingApproval: requestingApproval, failure: $0,
          status: $1)
      },
      build: { try .graphQL(endpoint, payload: payload, headers: headers) },
      decode: { envelope in
        guard let data = envelope.data else { throw PublishingError.rejected }
        if requestingApproval {
          guard Self.confirmsJoinRequest(data, root: root, community: community)
          else { throw PublishingError.rejected }
          return
        }
        // Joining may make the viewer a moderator or admin of a community they run.
        let role = data.at([root, "role"])?.stringValue ?? ""
        guard data.at([root, "id_str"])?.stringValue == community,
          desired ? ["Member", "Moderator", "Admin"].contains(role) : role == "NonMember"
        else { throw PublishingError.rejected }
      })
  }

  private func record(
    _ desired: Bool, endpoint: PipelineEndpoint, requestingApproval: Bool, failure: (any Error)?,
    status: Int?
  ) {
    sender.recordCommunityMembership(
      contractID: endpoint.key.contractID, desired: desired,
      requestingApproval: requestingApproval, failure: failure, status: status)
  }
}
