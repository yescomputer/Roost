import Foundation
import RoostContracts
public import RoostDomain
public import RoostIdentity
public import RoostNetworking
import RoostPlatform

/// A reviewed description of one post write: the endpoint, where its credentials come from and
/// how the body is built for one post.
public struct PostMutationRequestProfile: Sendable {
  public let endpoint: PipelineEndpoint
  public let bearer: TimelineBearer
  public let transactionIDs: Bool
  /// Headers set on the request itself (the observed `Content-Type`).
  public let requestHeaders: [String: String]
  /// `queryId` plus the one declared variable, set to the post's ID.
  public let payload: @Sendable (_ postID: String) throws -> GraphQLPayload
}

/// The post writes as `Contracts/reviewed.json` describes them (observed 2026-09-28): like,
/// repost and bookmark, each in both directions. Whether a request may be sent is still decided
/// by the pipeline's gate.
public struct ReviewedMutationCatalog: Sendable {
  public init() {}

  /// The account's own browser profile shapes the request headers.
  public func mutation(_ action: PostAction, desired: Bool, browser: BrowserProfile)
    -> PostMutationRequestProfile?
  {
    let contract = Self.contractID(action, desired: desired)
    return try? Self.profile(
      EndpointRegistry.bundled.reviewed.first {
        $0.contractID == contract && $0.channel == .web && $0.method == "POST"
      }, browser: browser)
  }

  /// The contract for an action and direction.
  static func contractID(_ action: PostAction, desired: Bool) -> String {
    switch (action, desired) {
    case (.like, true): "XGQL-339"
    case (.like, false): "XGQL-150"
    case (.repost, true): "XGQL-316"
    case (.repost, false): "XGQL-323"
    case (.bookmark, true): "RWEB-009"
    case (.bookmark, false): "RWEB-010"
    }
  }

  /// A write profile built only from the record: its key, digest, URL, the one variable that
  /// names the post, the observed body fields and headers, and whether it needs transaction IDs.
  static func profile(_ record: ReviewedEndpoint?, browser: BrowserProfile) throws
    -> PostMutationRequestProfile?
  {
    guard let record, record.response == .json, record.operationID != nil,
      record.method == "POST", record.encoding == .postObject,
      record.requestVariables.count == 1, let variable = record.requestVariables.first,
      let url = record.baseURL
    else { return nil }
    return PostMutationRequestProfile(
      endpoint: try record.writeEndpoint(
        url: url, browser: browser, graphQL: true, maximumBytes: 512 * 1024,
        timeout: "web-graphql-write"),
      bearer: record.bearer == .webClient ? .webClient : .none,
      transactionIDs: record.transactionID == .required,
      requestHeaders: record.contentTypeHeader,
      payload: { postID in try record.graphQLPayload(adding: [variable: .string(postID)]) })
  }
}

public enum PostMutationError: Error, Sendable, Equatable {
  /// No reviewed, enabled write for this action, or its prerequisites are missing; nothing was
  /// sent.
  case unavailable
  /// The server did not confirm the change.
  case rejected
}

/// Likes, reposts and bookmarks on X through the account's own request context: the web
/// client's token, CSRF and a verified transaction ID, and only once the pipeline's gate allows
/// the reviewed record. A write is confirmed only by the root the observation named; business
/// codes that mean "already so" count as confirmation only where they were observed. A sent
/// write that X neither confirmed nor refused with service codes throws
/// `MutationOutcomeUnknown`.
public struct LivePostMutations: PostMutationPerforming {
  private let sender: LiveRequestSender
  private let catalog: ReviewedMutationCatalog?
  private let challenges: ChallengeCoordinator
  private let satisfied: AlreadySatisfiedCodes

  public init(
    context: LiveRequestContext,
    catalog: ReviewedMutationCatalog?,
    satisfied: AlreadySatisfiedCodes = .observed
  ) {
    sender = context.sender
    self.catalog = catalog
    self.challenges = context.challenges
    self.satisfied = satisfied
  }

  public func perform(_ action: PostAction, desired: Bool, post: PostIdentity, owner: AccountRef)
    async throws -> MutationOutcome
  {
    guard let catalog, let browser = await sender.service.browserProfile(for: owner),
      let profile = catalog.mutation(action, desired: desired, browser: browser),
      sender.permits(
        profile.endpoint, bearer: profile.bearer, transactionIDs: profile.transactionIDs)
    else { throw PostMutationError.unavailable }
    let endpoint = profile.endpoint
    let payload = try profile.payload(post.postID)
    let headers = profile.requestHeaders
    let roots = endpoint.requiredRoots
    let dispatch = PostActionDispatch()
    do {
      try await sender.send(
        endpoint, bearer: profile.bearer, transactionIDs: profile.transactionIDs, owner: owner,
        browser: browser, challengePolicy: .stopWithoutReplay,
        wasDispatched: { dispatch.mark() },
        record: { failure, status in
          if let codes = alreadySatisfied(failure, action: action, desired: desired) {
            record(
              action, desired: desired, endpoint: endpoint, outcome: "alreadySatisfied",
              codes: codes)
          } else {
            record(action, desired: desired, endpoint: endpoint, failure: failure, status: status)
          }
        },
        build: { try .graphQL(endpoint, payload: payload, headers: headers) },
        decode: { envelope in
          // The observed roots carry "Done" or the changed post; nothing else confirms.
          guard case .object(let fields) = envelope.data,
            roots.allSatisfy({ fields[$0].map(Self.confirms) ?? false })
          else { throw PostMutationError.rejected }
        })
      return .applied
    } catch let error where alreadySatisfied(error, action: action, desired: desired) != nil {
      return .alreadySatisfied
    } catch {
      // Once sent, only service codes say X refused it; anything else leaves the result unknown.
      guard dispatch.dispatched, PublicationOutcome.serviceCodes(error).isEmpty else { throw error }
      throw MutationOutcomeUnknown()
    }
  }

  /// The service codes of a failure X sends when the state already matched, or nil.
  private func alreadySatisfied(_ failure: (any Error)?, action: PostAction, desired: Bool)
    -> [Int]?
  {
    guard case RequestFailure.envelope(let envelope)? = failure else { return nil }
    let codes = envelope.serviceErrors.compactMap(\.code)
    return satisfied.satisfied(action, desired: desired, serviceCodes: codes) ? codes : nil
  }

  private static func confirms(_ value: JSONValue) -> Bool {
    switch value {
    case .string(let text): text == "Done"
    case .object(let object): !object.isEmpty
    default: false
    }
  }

  private func record(
    _ action: PostAction, desired: Bool, endpoint: PipelineEndpoint, failure: (any Error)?,
    status: Int?
  ) {
    let (outcome, status, codes) =
      failure.map(RequestOutcome.describe) ?? ("committed", status, [])
    record(
      action, desired: desired, endpoint: endpoint, outcome: outcome, status: status,
      codes: codes)
  }

  private func record(
    _ action: PostAction, desired: Bool, endpoint: PipelineEndpoint, outcome: String,
    status: Int? = nil, codes: [Int]
  ) {
    sender.recordPostMutation(
      contractID: endpoint.key.contractID, action: action.rawValue, desired: desired,
      outcome: outcome, status: status, codes: codes)
  }
}

extension AlreadySatisfiedCodes {
  /// Codes seen from X for a write whose state already matched: on 2026-09-28 a like of a post
  /// already liked and a bookmark of a post already bookmarked each answered HTTP 200 with code
  /// 139. No code has been seen for the other writes, so their errors stay errors.
  public nonisolated static let observed = AlreadySatisfiedCodes([
    .init(.like, desired: true): [139], .init(.bookmark, desired: true): [139],
  ])
}
