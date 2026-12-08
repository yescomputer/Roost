import Foundation
import RoostContracts
public import RoostDomain
import RoostIdentity
import RoostNetworking
import RoostPlatform
import RoostProtocol

public struct LiveHiddenReplies: HiddenReplyManaging {
  private let sender: LiveRequestSender
  private let verifier: any ThreadPostVerifying
  public init(
    context: LiveRequestContext,
    verifier: any ThreadPostVerifying
  ) {
    sender = context.sender
    self.verifier = verifier
  }
  /// The root, the reply, and the hidden directory are read together.
  public func refresh(_ target: HiddenReplyTarget) async throws -> HiddenReplySnapshot {
    guard target.root != target.reply else { throw PostManagementError.unavailable }
    async let root = verifier.detail(target.root, owner: target.owner)
    async let reply = verifier.detail(target.reply, owner: target.owner)
    async let directory = readDirectory(target)
    try Self.eligible(target, root: try await root, reply: try await reply)
    return HiddenReplySnapshot(target: target, state: try await directory.state(of: target.reply))
  }
  /// One moderation write, confirmed by X's `"Done"` acknowledgement. The snapshot passed in
  /// came from an eligible refresh; a reply beyond the directory's first page can still change.
  public func change(_ hidden: Bool, from expected: HiddenReplySnapshot) async throws
    -> HiddenReplySnapshot
  {
    let target = expected.target
    let desired: HiddenReplyState = hidden ? .hidden : .visible
    if expected.state == desired { return expected }
    guard target.root != target.reply,
      let browser = await sender.service.browserProfile(for: target.owner),
      let record = EndpointRegistry.bundled.reviewed(hidden ? .rweb038Web1 : .rweb039Web1),
      let url = URL(string: record.url)
    else { throw PostManagementError.unavailable }
    let endpoint = try record.writeEndpoint(
      url: url, browser: browser, graphQL: true,
      maximumBytes: 1024 * 1024, timeout: "hidden-reply-change")
    let bearer: TimelineBearer = record.bearer == .webClient ? .webClient : .none
    let transactionIDs = record.transactionID == .required
    guard sender.permits(endpoint, bearer: bearer, transactionIDs: transactionIDs) else {
      throw PostManagementError.unavailable
    }
    let payload = try record.graphQLPayload(adding: ["tweetId": .string(target.reply.postID)])
    let root = hidden ? "tweet_moderate_put" : "tweet_unmoderate_put"
    try await sender.send(
      endpoint, bearer: bearer, transactionIDs: transactionIDs,
      owner: target.owner, browser: browser,
      challengePolicy: .stopWithoutReplay,
      record: { recordOutcome(record.contractID, hidden ? "hide" : "unhide", $0, $1) },
      build: { try .graphQL(endpoint, payload: payload, headers: record.contentTypeHeader) },
      decode: { envelope in
        guard envelope.error.transportStatus == 200, envelope.data?.at([root]) == .string("Done")
        else { throw PostManagementError.unconfirmed }
      })
    return HiddenReplySnapshot(target: target, state: desired)
  }
  private static func eligible(
    _ target: HiddenReplyTarget, root: ThreadPostDetail, reply: ThreadPostDetail
  ) throws {
    guard root.post == target.root, root.author.userID == target.owner.id.userID,
      root.parent == nil, root.conversation == target.root, root.managementAvailable,
      root.communityID == nil
    else { throw PostManagementError.unavailable }
    guard reply.post == target.reply, reply.author.userID != target.owner.id.userID,
      reply.parent != nil, reply.conversation == target.root, reply.managementAvailable,
      reply.communityID == nil
    else { throw PostManagementError.unavailable }
  }
  private func readDirectory(_ target: HiddenReplyTarget) async throws -> HiddenRepliesSnapshot {
    guard let browser = await sender.service.browserProfile(for: target.owner),
      let profile = try ReviewedTimelineCatalog.profile(
        EndpointRegistry.bundled.reviewed(.xgql373Web1), browser: browser,
        maximumRedirectHops: 0, maximumAttempts: 1,
        values: { _ in ["rootTweetId": .string(target.root.postID)] }),
      sender.permits(
        profile.endpoint, bearer: profile.bearer, transactionIDs: profile.transactionIDs)
    else { throw PostManagementError.unavailable }
    let payload = try profile.payload(
      TimelinePageRequest(
        query: QueryIdentity(
          account: target.owner.id, timeline: .hiddenReplies, owner: target.root.postID),
        direction: .refresh, cursor: nil))
    return try await sender.send(
      profile.endpoint, bearer: profile.bearer,
      transactionIDs: profile.transactionIDs, owner: target.owner, browser: browser,
      challengePolicy: .stopWithoutReplay,
      record: { recordOutcome("XGQL-373", "read-hidden-replies", $0, $1) },
      build: { try .graphQL(profile.endpoint, payload: payload, headers: profile.requestHeaders) },
      decode: { envelope in
        guard envelope.error.transportStatus == 200, let data = envelope.data else {
          throw PostManagementError.unconfirmed
        }
        return try HiddenRepliesSnapshot.decode(data, root: target.root)
      })
  }
  private func recordOutcome(
    _ contract: String, _ action: String, _ error: (any Error)?, _ status: Int?
  ) {
    sender.recordPostManagement(
      contractID: contract, action: action, failure: error, status: status)
  }
}
