public import Foundation
import RoostContracts
public import RoostDomain
public import RoostIdentity
import RoostNetworking
import RoostPlatform
import RoostProtocol

/// A single request at each write step, confirmed from its response: a create returns the new
/// `rest_id` and every other write returns `"Done"`. No retry or WebView fallback; lists are
/// read only for display and for recovering an outcome that stayed unknown.
public struct LiveUnsentPosts: UnsentPostServing {
  private let sender: LiveRequestSender
  private let now: @Sendable () -> Date
  public init(context: LiveRequestContext, now: @escaping @Sendable () -> Date = { Date() }) {
    sender = context.sender
    self.now = now
  }
  public func list(_ kind: UnsentKind, owner: AccountRef) async throws -> [UnsentPost] {
    let recordID: EndpointID = kind == .draft ? .rweb063Web1 : .rweb065Web1
    guard let record = EndpointRegistry.bundled.reviewed(recordID),
      let browser = await sender.service.browserProfile(for: owner),
      let profile = try ReviewedTimelineCatalog.profile(
        record, browser: browser,
        maximumRedirectHops: 0, maximumAttempts: 1, values: { _ in [:] })
    else { throw UnsentError.unavailable }
    let payload = try record.graphQLPayload(adding: [:])
    let result = try await sender.send(
      profile.endpoint, bearer: profile.bearer,
      transactionIDs: profile.transactionIDs, owner: owner, browser: browser,
      challengePolicy: .stopWithoutReplay, record: { _, _ in },
      build: { try .graphQL(profile.endpoint, payload: payload, headers: profile.requestHeaders) },
      decode: { envelope in
        guard envelope.error.transportStatus == 200, let data = envelope.data else {
          throw UnsentError.unconfirmed
        }
        return try UnsentNormalizer.list(data, kind: kind)
      })
    guard
      result.allSatisfy({ $0.kind == kind && (kind != .draft || $0.authorID == owner.id.userID) })
    else {
      throw UnsentError.unconfirmed
    }
    return result
  }
  public func write(
    _ operation: UnsentOperation, content: UnsentContent, expected: [UnsentPost],
    owner: AccountRef, beforeSend: @escaping @Sendable () async throws -> Void,
    onDispatched: @escaping @Sendable () -> Void
  ) async throws -> String? {
    try Self.validate(operation, content: content, expected: expected, now: now())
    for target in expected {
      guard target.kind == operation.kind else { throw UnsentError.changed }
      if target.kind == .scheduled {
        guard target.state == .scheduled, let date = target.executeAt, date > now() else {
          throw UnsentError.unavailable
        }
      }
    }
    let specification = try Self.specification(operation, content: content)
    guard let record = EndpointRegistry.bundled.reviewed(specification.record),
      let url = URL(string: record.url),
      let browser = await sender.service.browserProfile(for: owner)
    else { throw UnsentError.unavailable }
    let endpoint = try record.writeEndpoint(
      url: url, browser: browser, graphQL: true,
      maximumBytes: 4 * 1024 * 1024, timeout: "unsent-post-write")
    let bearer: TimelineBearer = record.bearer == .webClient ? .webClient : .none
    let transactionIDs = record.transactionID == .required
    guard sender.permits(endpoint, bearer: bearer, transactionIDs: transactionIDs) else {
      throw UnsentError.unavailable
    }
    let payload = try record.graphQLPayload(adding: specification.values)
    let now = self.now
    return try await sender.send(
      endpoint, bearer: bearer, transactionIDs: transactionIDs,
      owner: owner, browser: browser, scope: .background,
      challengePolicy: .stopWithoutReplay, beforeSend: beforeSend,
      wasDispatched: onDispatched,
      record: { _, _ in },
      build: {
        // A selected time can expire during material/header preparation.
        try Self.validate(operation, content: content, expected: expected, now: now())
        return try .graphQL(endpoint, payload: payload, headers: record.contentTypeHeader)
      },
      decode: { envelope in
        guard envelope.error.transportStatus == 200, let data = envelope.data else {
          throw UnsentError.unconfirmed
        }
        if operation.isCreate {
          guard let id = data.at(["tweet", "rest_id"])?.stringValue, UnsentContent.validID(id)
          else { throw UnsentError.unconfirmed }
          return id
        }
        guard data.at([specification.root]) == .string("Done") else {
          throw UnsentError.unconfirmed
        }
        return nil
      })
  }
  public static func validate(
    _ operation: UnsentOperation, content: UnsentContent, expected: [UnsentPost], now: Date
  ) throws {
    guard !operation.targetIDs.contains(where: { !UnsentContent.validID($0) }),
      Set(operation.targetIDs).count == operation.targetIDs.count,
      Set(expected.map(\.id)).count == expected.count,
      expected.allSatisfy({ $0.kind == operation.kind }),
      Set(expected.map(\.id)) == Set(operation.targetIDs)
    else { throw UnsentError.unavailable }
    if !operation.isDelete {
      guard
        UnsentEligibility.content(content, scheduled: operation.kind == .scheduled) == .supported
      else { throw UnsentError.unavailable }
    }
    if case .deleteDrafts(let ids) = operation, ids.isEmpty { throw UnsentError.unavailable }
    if case .publishDraft = operation { throw UnsentError.unavailable }
    if let seconds = operation.executeAtSeconds {
      let date = Date(timeIntervalSince1970: Double(seconds))
      guard try ScheduleTime.seconds(date, now: now) == seconds else {
        throw UnsentError.unavailable
      }
    }
  }
  private static func specification(_ operation: UnsentOperation, content: UnsentContent) throws
    -> (record: EndpointID, root: String, values: [String: JSONValue])
  {
    let request = JSONValue.object(content.fields)
    switch operation {
    case .createDraft:
      return (.xgql422Web1, "tweet", ["post_tweet_request": request])
    case .editDraft(let id):
      return (
        .xgql334Web1, "drafttweet_put",
        ["draft_tweet_id": .string(id), "post_tweet_request": request]
      )
    case .deleteDrafts(let ids):
      return (
        .rweb064Web1, "draft_tweets_batch_delete",
        ["draft_tweet_ids": .array(ids.map(JSONValue.string))]
      )
    case .deletePublishedDraft(let id):
      return (.xgql322Web1, "drafttweet_delete", ["draft_tweet_id": .string(id)])
    case .createScheduled(let seconds):
      return (
        .rweb066Web1, "tweet", ["execute_at": .integer(seconds), "post_tweet_request": request]
      )
    case .editScheduled(let id, let seconds):
      return (
        .rweb067Web1, "scheduledtweet_put",
        [
          "scheduled_tweet_id": .string(id), "execute_at": .integer(seconds),
          "post_tweet_request": request,
        ]
      )
    case .deleteScheduled(let id):
      return (.rweb068Web1, "scheduledtweet_delete", ["scheduled_tweet_id": .string(id)])
    case .publishDraft: throw UnsentError.unavailable
    }
  }
}
