public import Foundation
import RoostContracts
public import RoostDomain
public import RoostIdentity
public import RoostNetworking
import RoostPlatform

/// A reviewed description of following (X-REST-09) or unfollowing (X-REST-10) one account: a
/// form POST to the API host whose fixed fields the observation proved.
public struct FollowRequestProfile: Sendable {
  public let endpoint: PipelineEndpoint
  public let bearer: TimelineBearer
  public let transactionIDs: Bool
  public let contentType: String
  /// The form body for one user; only the declared field names the user.
  public let body: @Sendable (_ userID: String) throws -> Data
}

/// Following as `Contracts/reviewed.json` describes it. Whether a request may be sent is still
/// decided by the pipeline's gate.
public struct ReviewedFollowCatalog: Sendable {
  public init() {}

  public func follow(_ desired: Bool, browser: BrowserProfile) -> FollowRequestProfile? {
    let contract = desired ? "X-REST-09" : "X-REST-10"
    return try? Self.profile(
      EndpointRegistry.bundled.reviewed.first {
        $0.contractID == contract && $0.channel == .web && $0.encoding == .form
      }, browser: browser)
  }

  static func profile(_ record: ReviewedEndpoint?, browser: BrowserProfile) throws
    -> FollowRequestProfile?
  {
    guard let record, record.response == .json, record.method == "POST",
      record.operationID == nil, record.requestVariables.count == 1,
      let field = record.requestVariables.first, let url = record.baseURL,
      let contentType = record.headers["content-type"]
    else { return nil }
    return FollowRequestProfile(
      endpoint: try record.writeEndpoint(
        url: url, browser: browser, graphQL: false, maximumBytes: 512 * 1024,
        timeout: "web-rest-write"),
      bearer: record.bearer == .webClient ? .webClient : .none,
      transactionIDs: record.transactionID == .required, contentType: contentType,
      body: { userID in
        let values = try record.variables(adding: [field: .string(userID)])
        // Fixed fields in the observed order's stable form: sorted by name.
        let fields = try values.keys.sorted().map { name in
          guard let value = values[name]?.stringValue else { throw PublishingError.unavailable }
          return FormField(name, value)
        }
        return FormEncoder.encode(fields)
      })
  }
}

/// Follows and unfollows on X through the account's request context: the web client's token,
/// CSRF and a verified transaction ID, sent once. X answers with the user; a change counts as
/// confirmed only when that user is the one asked for.
public struct LiveFollowing: FollowPerforming {
  private let sender: LiveRequestSender
  private let catalog: ReviewedFollowCatalog?
  private let challenges: ChallengeCoordinator

  public init(
    context: LiveRequestContext,
    catalog: ReviewedFollowCatalog?
  ) {
    sender = context.sender
    self.catalog = catalog
    self.challenges = context.challenges
  }

  public func setFollowing(_ desired: Bool, user: UserIdentity, owner: AccountRef) async throws
    -> MutationOutcome
  {
    guard user.userID != owner.id.userID, let catalog,
      let browser = await sender.service.browserProfile(for: owner),
      let profile = catalog.follow(desired, browser: browser),
      sender.permits(
        profile.endpoint, bearer: profile.bearer, transactionIDs: profile.transactionIDs)
    else { throw PublishingError.unavailable }
    let endpoint = profile.endpoint
    let body = try profile.body(user.userID)
    let contentType = profile.contentType
    return try await sender.send(
      endpoint, bearer: profile.bearer, transactionIDs: profile.transactionIDs, owner: owner,
      browser: browser, challengePolicy: .stopWithoutReplay,
      record: { record(desired, endpoint: endpoint, failure: $0, status: $1) },
      build: { .post(endpoint.baseURL, body: body, contentType: contentType) },
      decode: { envelope in
        guard envelope.data?.at(["id_str"])?.stringValue == user.userID else {
          throw PublishingError.rejected
        }
        return .applied
      })
  }

  private func record(
    _ desired: Bool, endpoint: PipelineEndpoint, failure: (any Error)?, status: Int?
  ) {
    sender.recordFollow(
      contractID: endpoint.key.contractID, desired: desired, failure: failure, status: status)
  }
}
