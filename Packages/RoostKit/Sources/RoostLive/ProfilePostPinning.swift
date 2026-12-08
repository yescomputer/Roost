import Foundation
import RoostContracts
public import RoostDomain
import RoostIdentity
import RoostNetworking
import RoostPlatform
import RoostProtocol

public struct LiveProfilePostPinning: ProfilePostPinManaging {
  private let sender: LiveRequestSender
  private let verifier: any ThreadPostVerifying
  public init(
    context: LiveRequestContext,
    verifier: any ThreadPostVerifying
  ) {
    sender = context.sender
    self.verifier = verifier
  }

  /// The post and the profile's current pin are read together.
  public func refresh(_ target: PostManagementTarget) async throws -> ProfilePostPinSnapshot {
    async let read = verifier.detail(target.post, owner: target.owner)
    async let pin = profile(target.owner)
    let detail = try await read
    guard detail.post == target.post, detail.author.userID == target.owner.id.userID,
      detail.managementAvailable, detail.communityID == nil
    else { throw PostManagementError.unavailable }
    return ProfilePostPinSnapshot(target: target, pin: try await pin)
  }

  public func change(_ pinning: Bool, from expected: ProfilePostPinSnapshot) async throws
    -> ProfilePostPinSnapshot
  {
    let target = expected.target
    let desired: ProfilePostPin = pinning ? .post(target.post) : .none
    // The snapshot the person confirmed is the baseline; X's acknowledgement confirms the pin.
    if expected.pin == desired { return expected }
    guard pinning || expected.pin == .post(target.post),
      let browser = await sender.service.browserProfile(for: target.owner),
      let record = EndpointRegistry.bundled.reviewed(pinning ? .xgql379Web1 : .xgql153Web1),
      let url = URL(string: record.url)
    else { throw PostManagementError.unconfirmed }
    let endpoint = try record.writeEndpoint(
      url: url, browser: browser, graphQL: true,
      maximumBytes: 1024 * 1024, timeout: "profile-post-pin")
    let bearer: TimelineBearer = record.bearer == .webClient ? .webClient : .none
    let transactionIDs = record.transactionID == .required
    guard sender.permits(endpoint, bearer: bearer, transactionIDs: transactionIDs) else {
      throw PostManagementError.unavailable
    }
    let payload = try record.graphQLPayload(adding: ["tweet_id": .string(target.post.postID)])
    try await sender.send(
      endpoint, bearer: bearer, transactionIDs: transactionIDs,
      owner: target.owner, browser: browser,
      challengePolicy: .stopWithoutReplay,
      record: { recordOutcome(record.contractID, pinning ? "pin" : "unpin", $0, $1) },
      build: { try .graphQL(endpoint, payload: payload, headers: record.contentTypeHeader) },
      decode: { envelope in
        guard envelope.error.transportStatus == 200, let data = envelope.data else {
          throw PostManagementError.unconfirmed
        }
        try ProfilePostPin.acknowledgement(data, pinning: pinning)
      })
    return ProfilePostPinSnapshot(target: target, pin: desired)
  }

  private func profile(_ owner: AccountRef) async throws -> ProfilePostPin {
    guard let browser = await sender.service.browserProfile(for: owner),
      let profile = try ReviewedTimelineCatalog.profile(
        EndpointRegistry.bundled.reviewed(.xgql438Web1), browser: browser,
        maximumRedirectHops: 0, maximumAttempts: 1,
        values: { _ in ["userId": .string(owner.id.userID)] }),
      sender.permits(
        profile.endpoint, bearer: profile.bearer,
        transactionIDs: profile.transactionIDs)
    else { throw PostManagementError.unavailable }
    let payload = try profile.payload(
      TimelinePageRequest(
        query: QueryIdentity(account: owner.id, timeline: .user, owner: owner.id.userID),
        direction: .refresh, cursor: nil))
    return try await sender.send(
      profile.endpoint, bearer: profile.bearer,
      transactionIDs: profile.transactionIDs, owner: owner, browser: browser,
      challengePolicy: .stopWithoutReplay,
      record: { recordOutcome("XGQL-438", "read-profile-pin", $0, $1) },
      build: { try .graphQL(profile.endpoint, payload: payload, headers: profile.requestHeaders) },
      decode: { envelope in
        guard envelope.error.transportStatus == 200, let data = envelope.data else {
          throw PostManagementError.unconfirmed
        }
        return try ProfilePostPin.decode(data, owner: UserIdentity(userID: owner.id.userID))
      })
  }

  private func recordOutcome(
    _ contract: String, _ action: String, _ error: (any Error)?,
    _ status: Int?
  ) {
    sender.recordPostManagement(
      contractID: contract, action: action, failure: error, status: status)
  }
}
