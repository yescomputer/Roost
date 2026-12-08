import Foundation
import RoostContracts
public import RoostDomain
public import RoostIdentity
import RoostNetworking
import RoostPlatform
import RoostProtocol
import Synchronization

public struct LiveThreadPostVerifier: ThreadPostVerifying {
  private let sender: LiveRequestSender
  private let kind: String
  private let scope: RequestScope
  private let shared: SharedPostDetails?
  /// `sharing` lets concurrent callers asking for the same post join one in-flight read, as
  /// the sections of one post-management sheet do when it opens.
  public init(
    context: LiveRequestContext,
    kind: String = "thread-detail",
    scope: RequestScope = .background,
    sharing: Bool = false
  ) {
    sender = context.sender
    self.kind = kind
    self.scope = scope
    shared = sharing ? SharedPostDetails() : nil
  }

  public func detail(_ post: PostIdentity, owner: AccountRef) async throws -> ThreadPostDetail {
    guard let shared else { return try await read(post, owner: owner) }
    return try await shared.detail(post, owner: owner) { try await read(post, owner: owner) }
  }

  private func read(_ post: PostIdentity, owner: AccountRef) async throws -> ThreadPostDetail {
    let notBefore = ContinuousClock.now
    guard !post.postID.isEmpty, let browser = await sender.service.browserProfile(for: owner),
      let profile = try ReviewedTimelineCatalog.profile(
        EndpointRegistry.bundled.reviewed(.xgql440Web1), browser: browser,
        maximumRedirectHops: 0, maximumAttempts: 1,
        values: { _ in ["focalTweetId": .string(post.postID)] }),
      sender.permits(
        profile.endpoint, bearer: profile.bearer,
        transactionIDs: profile.transactionIDs)
    else { throw PublishingError.unavailable }
    let payload = try profile.payload(
      TimelinePageRequest(
        query: QueryIdentity(account: owner.id, timeline: .post, owner: post.postID),
        direction: .refresh, cursor: nil))
    return try await sender.send(
      profile.endpoint, bearer: profile.bearer, transactionIDs: profile.transactionIDs,
      owner: owner, browser: browser, scope: scope, readNotBefore: notBefore,
      challengePolicy: .stopWithoutReplay,
      record: { failure, status in
        sender.recordPublishing(
          contractID: "XGQL-440", kind: kind, failure: failure, status: status)
      },
      build: { try .graphQL(profile.endpoint, payload: payload, headers: profile.requestHeaders) },
      decode: { envelope in
        guard let data = envelope.data else { throw ThreadDetailError.unconfirmed }
        var detail = try ThreadPostDetail.decode(
          data, timelinePath: profile.normalization.timelinePath,
          post: post)
        if detail.conversationMuted != nil {
          detail.conversationMuteObservation = envelope.observation
        }
        return detail
      })
  }
}

/// One in-flight detail read per account and post; it is forgotten as soon as it finishes, so
/// a later call always reads again.
final class SharedPostDetails: Sendable {
  private struct Key: Hashable, Sendable {
    let owner: AccountRef
    let post: PostIdentity
  }
  private let reads = Mutex<[Key: Task<ThreadPostDetail, any Error>]>([:])
  func detail(
    _ post: PostIdentity, owner: AccountRef,
    read: @escaping @Sendable () async throws -> ThreadPostDetail
  ) async throws -> ThreadPostDetail {
    let key = Key(owner: owner, post: post)
    let task = reads.withLock { reads in
      if let running = reads[key] { return running }
      let task = Task { try await read() }
      reads[key] = task
      return task
    }
    defer { reads.withLock { if $0[key] == task { $0[key] = nil } } }
    return try await task.value
  }
}

#if DEBUG
  extension LiveThreadPostVerifier {
    /// Debug cleanup evidence: a fresh exact focal item with an empty tweet_results, the
    /// unavailable shape observed after deleting this run's own post. Missing roots, a missing
    /// focal item or a read error are not absence evidence.
    public func verifyUnsentProbePostAbsent(_ post: PostIdentity, owner: AccountRef) async throws
      -> Bool
    {
      guard let browser = await sender.service.browserProfile(for: owner),
        let profile = try ReviewedTimelineCatalog.profile(
          EndpointRegistry.bundled.reviewed(.xgql440Web1), browser: browser,
          maximumRedirectHops: 0, maximumAttempts: 1,
          values: { _ in ["focalTweetId": .string(post.postID)] })
      else { throw PublishingError.unavailable }
      let payload = try profile.payload(
        TimelinePageRequest(
          query: QueryIdentity(account: owner.id, timeline: .post, owner: post.postID),
          direction: .refresh, cursor: nil))
      return try await sender.send(
        profile.endpoint, bearer: profile.bearer, transactionIDs: profile.transactionIDs,
        owner: owner, browser: browser, scope: .background, readNotBefore: .now,
        challengePolicy: .stopWithoutReplay, record: { _, _ in },
        build: {
          try .graphQL(profile.endpoint, payload: payload, headers: profile.requestHeaders)
        },
        decode: { envelope in
          guard envelope.error.transportStatus == 200, let data = envelope.data else {
            throw ThreadDetailError.unconfirmed
          }
          return try UnsentProbeFocalAbsence.matches(data, post: post)
        })
    }
  }
  enum UnsentProbeFocalAbsence {
    static func matches(_ data: JSONValue, post: PostIdentity) throws -> Bool {
      guard
        let instructions = data.at(["threaded_conversation_with_injections_v2", "instructions"])?
          .arrayValue
      else { throw ThreadDetailError.unconfirmed }
      let focal = instructions.flatMap { $0.at(["entries"])?.arrayValue ?? [] }.filter {
        $0.at(["entryId"]) == .string("tweet-" + post.postID)
      }
      guard focal.count == 1, let content = focal.first?.at(["content"]),
        content.at(["__typename"]) == .string("TimelineTimelineItem"),
        content.at(["itemContent", "__typename"]) == .string("TimelineTweet")
      else { return false }
      return content.at(["itemContent", "tweet_results"]) == .object([:])
    }
  }
#endif
