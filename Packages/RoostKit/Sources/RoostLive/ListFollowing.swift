import Foundation
import RoostContracts
public import RoostDomain
public import RoostIdentity
public import RoostNetworking
import RoostPlatform

/// A reviewed description of ListSubscribe (RWEB-013) or ListUnsubscribe (RWEB-014).
public struct ListFollowRequestProfile: Sendable {
  public let endpoint: PipelineEndpoint
  public let bearer: TimelineBearer
  public let transactionIDs: Bool
  public let requestHeaders: [String: String]
  /// Where the answer carries the list.
  public let root: String
  public let payload: @Sendable (_ list: String) throws -> GraphQLPayload
}

/// List following as `Contracts/reviewed.json` describes it (observed 2026-09-28).
public struct ReviewedListFollowCatalog: Sendable {
  public init() {}

  public func follow(_ desired: Bool, browser: BrowserProfile) -> ListFollowRequestProfile? {
    let contract = desired ? "RWEB-013" : "RWEB-014"
    return try? Self.profile(
      EndpointRegistry.bundled.reviewed.first {
        $0.contractID == contract && $0.channel == .web && $0.method == "POST"
      }, browser: browser)
  }

  /// X echoes the list with its banner and answered the observed changes with code 214 on that
  /// banner alone.
  static let tolerated: Set<ToleratedServiceError> = [
    ToleratedServiceError(code: 214, field: "default_banner_media_results")
  ]

  static func profile(_ record: ReviewedEndpoint?, browser: BrowserProfile) throws
    -> ListFollowRequestProfile?
  {
    guard let record, record.response == .json, record.operationID != nil,
      record.encoding == .postObject, record.requestVariables == ["listId"],
      record.requiredRoots.count == 1, let root = record.requiredRoots.first,
      let url = record.baseURL
    else { return nil }
    return ListFollowRequestProfile(
      endpoint: try record.writeEndpoint(
        url: url, browser: browser, graphQL: true, maximumBytes: 1024 * 1024,
        timeout: "web-graphql-write", tolerated: tolerated),
      bearer: record.bearer == .webClient ? .webClient : .none,
      transactionIDs: record.transactionID == .required,
      requestHeaders: record.contentTypeHeader, root: root,
      payload: { list in try record.graphQLPayload(adding: ["listId": .string(list)]) })
  }
}

/// List following through the account's request context, sent once. A change is confirmed
/// only when X answers with the list asked for, in the state asked for.
public struct LiveListFollowing: ListFollowChanging {
  private let sender: LiveRequestSender
  private let catalog: ReviewedListFollowCatalog?
  private let challenges: ChallengeCoordinator

  public init(
    context: LiveRequestContext,
    catalog: ReviewedListFollowCatalog?
  ) {
    sender = context.sender
    self.catalog = catalog
    self.challenges = context.challenges
  }

  public func setFollowing(_ desired: Bool, list: String, owner: AccountRef) async throws {
    guard !list.isEmpty, let catalog, let browser = await sender.service.browserProfile(for: owner),
      let profile = catalog.follow(desired, browser: browser),
      sender.permits(
        profile.endpoint, bearer: profile.bearer, transactionIDs: profile.transactionIDs)
    else { throw PublishingError.unavailable }
    let endpoint = profile.endpoint
    let payload = try profile.payload(list)
    let headers = profile.requestHeaders
    let root = profile.root
    try await sender.send(
      endpoint, bearer: profile.bearer, transactionIDs: profile.transactionIDs, owner: owner,
      browser: browser, challengePolicy: .stopWithoutReplay,
      record: { record(desired, endpoint: endpoint, failure: $0, status: $1) },
      build: { try .graphQL(endpoint, payload: payload, headers: headers) },
      decode: { envelope in
        guard let data = envelope.data, data.at([root, "id_str"])?.stringValue == list,
          data.at([root, "following"])?.boolValue == desired
        else { throw PublishingError.rejected }
      })
  }

  private func record(
    _ desired: Bool, endpoint: PipelineEndpoint, failure: (any Error)?, status: Int?
  ) {
    sender.recordListFollow(
      contractID: endpoint.key.contractID, desired: desired, failure: failure, status: status)
  }
}
