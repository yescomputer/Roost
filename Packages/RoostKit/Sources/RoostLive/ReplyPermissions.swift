import Foundation
import RoostContracts
public import RoostDomain
import RoostIdentity
import RoostNetworking
import RoostPlatform
import RoostProtocol
import Synchronization

/// The sheet's opening read supplies the current control and whether it may change; a write is
/// then confirmed by X's `"Done"` acknowledgement without another detail read.
public struct LiveReplyPermissions: ReplyPermissionManaging {
  private let sender: LiveRequestSender
  private let verifier: any ThreadPostVerifying
  public init(
    context: LiveRequestContext,
    verifier: any ThreadPostVerifying
  ) {
    sender = context.sender
    self.verifier = verifier
  }

  /// The post and the account's reply capability are read together.
  public func refresh(_ target: PostManagementTarget) async throws -> ReplyPermissionSnapshot {
    async let detail = ownRoot(target)
    async let permitted = canChange(target)
    return ReplyPermissionSnapshot(
      target: target, control: try await detail.replyControl, canChange: try await permitted)
  }

  private func canChange(_ target: PostManagementTarget) async throws -> Bool {
    guard let browser = await sender.service.browserProfile(for: target.owner),
      let profile = try ReviewedTimelineCatalog.profile(
        EndpointRegistry.bundled.reviewed(.rweb033Web1), browser: browser,
        maximumRedirectHops: 0, maximumAttempts: 1, values: { _ in [:] }),
      sender.permits(
        profile.endpoint, bearer: profile.bearer, transactionIDs: profile.transactionIDs)
    else { throw PostManagementError.unavailable }
    let payload = try profile.payload(
      TimelinePageRequest(
        query: EntityLookup.replyCapabilities.queryIdentity(account: target.owner.id),
        direction: .refresh, cursor: nil))
    return try await sender.send(
      profile.endpoint, bearer: profile.bearer, transactionIDs: profile.transactionIDs,
      owner: target.owner, browser: browser,
      challengePolicy: .stopWithoutReplay,
      record: { record("capabilities", contract: "RWEB-033", failure: $0, status: $1) },
      build: { try .graphQL(profile.endpoint, payload: payload, headers: profile.requestHeaders) },
      decode: { envelope in
        guard envelope.error.transportStatus == 200, let data = envelope.data else {
          throw PostManagementError.unconfirmed
        }
        return try ReplyControlCapability.canChange(data)
      })
  }

  public func change(_ desired: ReplyPermission, target: PostManagementTarget) async throws
    -> ReplyPermissionSnapshot
  {
    guard let browser = await sender.service.browserProfile(for: target.owner),
      let record = EndpointRegistry.bundled.reviewed(
        desired == .everyone ? .rweb035Web1 : .rweb034Web2),
      let url = URL(string: record.url)
    else { throw PostManagementError.unavailable }
    let endpoint = try record.writeEndpoint(
      url: url, browser: browser, graphQL: true, maximumBytes: 1024 * 1024,
      timeout: "reply-permission-change")
    let bearer: TimelineBearer = record.bearer == .webClient ? .webClient : .none
    let transactionIDs = record.transactionID == .required
    guard sender.permits(endpoint, bearer: bearer, transactionIDs: transactionIDs) else {
      throw PostManagementError.unavailable
    }
    var values: [String: JSONValue] = ["tweet_id": .string(target.post.postID)]
    if let mode = desired.creationMode { values["mode"] = .string(mode) }
    let payload = try record.graphQLPayload(adding: values)
    let root =
      desired == .everyone
      ? "tweet_conversation_control_delete" : "tweet_conversation_control_put"
    let dispatched = Mutex(false)
    do {
      try await sender.send(
        endpoint, bearer: bearer, transactionIDs: transactionIDs, owner: target.owner,
        browser: browser,
        challengePolicy: .stopWithoutReplay, wasDispatched: { dispatched.withLock { $0 = true } },
        record: {
          self.record(desired.rawValue, contract: record.contractID, failure: $0, status: $1)
        },
        build: { try .graphQL(endpoint, payload: payload, headers: record.contentTypeHeader) },
        decode: { envelope in
          guard envelope.error.transportStatus == 200,
            envelope.data?.at([root]) == .string("Done")
          else { throw PostManagementError.unconfirmed }
        })
    } catch {
      throw Self.preAck(error, wasDispatched: dispatched.withLock { $0 })
    }
    return ReplyPermissionSnapshot(target: target, control: desired.control, canChange: true)
  }

  private func ownRoot(_ target: PostManagementTarget) async throws -> ThreadPostDetail {
    let value = try await verifier.detail(target.post, owner: target.owner)
    guard value.post == target.post, value.author.userID == target.owner.id.userID,
      value.parent == nil, value.conversation == target.post, value.communityID == nil,
      value.replyControl != .unavailable, value.managementAvailable
    else { throw PostManagementError.unavailable }
    return value
  }

  /// A complete write response with a business code is a definitive refusal even after
  /// dispatch, unless the response was discarded because ownership or credentials changed.
  /// Without a trusted response, the handoff is the boundary: only a pre-dispatch failure can
  /// be a network failure or unavailable.
  static func preAck(_ error: any Error, wasDispatched: Bool) -> any Error {
    let (outcome, _, codes) = RequestOutcome.describe(error)
    // A complete write response can carry a definite refusal, provided the response was not
    // discarded for a superseded/rotated credential. A timeout, cancellation or any failure
    // without a trusted response cannot prove the write did not happen.
    if wasDispatched {
      // Only a complete, non-partial envelope proves a definite refusal; a timeout, a
      // discarded superseded response or a partial body stays unknown.
      if let request = error as? RequestFailure, case .envelope(let envelope) = request,
        envelope.transportFailure == nil, !envelope.partialData,
        let code = envelope.serviceErrors.compactMap({ $0.code }).first
      {
        return PostManagementError.refused(code)
      }
      return PostManagementError.unknown
    }
    if let code = codes.first { return PostManagementError.refused(code) }
    if let error = error as? PostManagementError {
      switch error {
      case .refused, .network, .unavailable: return error
      case .unconfirmed, .unknown: return PostManagementError.network
      }
    }
    if outcome == "superseded" || outcome == "credential-conflict" {
      return PostManagementError.unavailable
    }
    if outcome == "unavailable" { return PostManagementError.unavailable }
    if outcome.hasPrefix("scheduling-") || outcome.hasPrefix("material-")
      || outcome == "invalid-request" || outcome == "challenged"
      || outcome == "cancelled" || outcome.hasPrefix("transport-")
    {
      return PostManagementError.network
    }
    return PostManagementError.network
  }

  private func record(_ action: String, contract: String, failure: (any Error)?, status: Int?) {
    sender.recordPostManagement(
      contractID: contract, action: action, failure: failure, status: status)
  }
}
