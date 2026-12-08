import Foundation
import RoostContracts
public import RoostDomain
public import RoostIdentity
public import RoostNetworking
import RoostPlatform

/// A reviewed description of PinTimeline (XGQL-378) or UpdatePinnedTimelines (XGQL-154).
public struct PinningRequestProfile: Sendable {
  public let endpoint: PipelineEndpoint
  public let bearer: TimelineBearer
  public let transactionIDs: Bool
  public let requestHeaders: [String: String]
  public let variable: String
  public let payload: @Sendable (_ value: JSONValue) throws -> GraphQLPayload
}

/// Pinning from reviewed records. Lists and communities use the original profile;
/// updates containing topics require the separately observed Tag profile.
public struct ReviewedPinningCatalog: Sendable {
  public init() {}

  public func pin(browser: BrowserProfile) -> PinningRequestProfile? {
    try? Self.profile(record("XGQL-378"), browser: browser)
  }

  public func update(browser: BrowserProfile) -> PinningRequestProfile? {
    try? Self.profile(record("XGQL-154"), browser: browser)
  }

  public func updateTags(browser: BrowserProfile) -> PinningRequestProfile? {
    try? Self.profile(EndpointRegistry.bundled.reviewed(.xgql154Web2), browser: browser)
  }

  private func record(_ contractID: String) -> ReviewedEndpoint? {
    EndpointRegistry.bundled.reviewed.first {
      $0.contractID == contractID && $0.channel == .web && $0.method == "POST"
    }
  }

  /// X echoes a pinned list with its banner, and on 2026-09-28 answered a confirmed change with
  /// code 214 on that banner alone, as it does on the lists page.
  static let tolerated: Set<ToleratedServiceError> = [
    ToleratedServiceError(code: 214, field: "default_banner_media_results")
  ]

  static func profile(_ record: ReviewedEndpoint?, browser: BrowserProfile) throws
    -> PinningRequestProfile?
  {
    guard let record, record.response == .json, record.operationID != nil,
      record.method == "POST", record.encoding == .postObject,
      record.requestVariables.count == 1, let variable = record.requestVariables.first,
      let url = record.baseURL
    else { return nil }
    return PinningRequestProfile(
      endpoint: try record.writeEndpoint(
        url: url, browser: browser, graphQL: true, maximumBytes: 1024 * 1024,
        timeout: "web-graphql-write", tolerated: Self.tolerated),
      bearer: record.bearer == .webClient ? .webClient : .none,
      transactionIDs: record.transactionID == .required,
      requestHeaders: record.contentTypeHeader, variable: variable,
      payload: { value in try record.graphQLPayload(adding: [variable: value]) })
  }
}

/// Pinning through the account's request context, sent once. PinTimeline is confirmed by a
/// `PinTimelineSuccessResult`; UpdatePinnedTimelines by `update_pinned_timelines.pinned_timelines`.
public struct LivePinning: PinnedTimelinesChanging {
  private let sender: LiveRequestSender
  private let catalog: ReviewedPinningCatalog?
  private let challenges: ChallengeCoordinator

  /// Without a catalog nothing can be pinned (local test accounts never reach X).
  public init(
    context: LiveRequestContext,
    catalog: ReviewedPinningCatalog?
  ) {
    sender = context.sender
    self.catalog = catalog
    self.challenges = context.challenges
  }

  static func item(_ target: PinnedTimelineTarget) -> JSONValue {
    if case .tag(let tag) = target {
      return .object([
        "id": .string("0"), "pinned_timeline_type": .string("Tag"), "str_id": .string(tag),
      ])
    }
    return .object(["id": .string(target.id), "pinned_timeline_type": .string(target.pinnedType)])
  }

  public func pin(_ target: PinnedTimelineTarget, owner: AccountRef) async throws {
    // The official topic manager replaces the full set; no Tag PinTimeline was observed.
    if case .tag = target { throw PublishingError.unavailable }
    try await change(owner, kind: "pin", items: 1, value: Self.item(target)) {
      $0.pin(browser: $1)
    } confirm: { data in
      guard data.at(["pin_timeline", "__typename"]) == .string("PinTimelineSuccessResult") else {
        throw PublishingError.rejected
      }
    }
  }

  public func setPinned(_ targets: [PinnedTimelineTarget], owner: AccountRef) async throws {
    guard Set(targets).count == targets.count else { throw PublishingError.rejected }
    try await change(
      owner, kind: "update", items: targets.count, value: .array(targets.map(Self.item))
    ) {
      targets.contains(where: { if case .tag = $0 { true } else { false } })
        ? $0.updateTags(browser: $1) : $0.update(browser: $1)
    } confirm: { data in
      guard let rows = data.at(["update_pinned_timelines", "pinned_timelines"])?.arrayValue else {
        throw PublishingError.rejected
      }
      let echoed = try rows.map { row -> PinnedTimelineTarget in
        switch row.at(["__typename"])?.stringValue {
        case "ListPinnedTimeline":
          guard let id = row.at(["list", "id_str"])?.stringValue else {
            throw PublishingError.rejected
          }
          return .list(id)
        case "CommunityPinnedTimeline":
          guard let id = row.at(["community_results", "result", "id_str"])?.stringValue else {
            throw PublishingError.rejected
          }
          return .community(id)
        case "TagPinnedTimeline":
          guard let id = row.at(["tag"])?.stringValue, !id.isEmpty else {
            throw PublishingError.rejected
          }
          return .tag(id)
        default: throw PublishingError.rejected
        }
      }
      guard echoed == targets else { throw PublishingError.rejected }
    }
  }

  private func change(
    _ owner: AccountRef, kind: String, items: Int, value: JSONValue,
    pick: (ReviewedPinningCatalog, BrowserProfile) -> PinningRequestProfile?,
    confirm: @escaping @Sendable (JSONValue) throws -> Void
  ) async throws {
    guard let catalog, let browser = await sender.service.browserProfile(for: owner),
      let profile = pick(catalog, browser),
      sender.permits(
        profile.endpoint, bearer: profile.bearer, transactionIDs: profile.transactionIDs)
    else { throw PublishingError.unavailable }
    let endpoint = profile.endpoint
    let payload = try profile.payload(value)
    let headers = profile.requestHeaders
    try await sender.send(
      endpoint, bearer: profile.bearer, transactionIDs: profile.transactionIDs, owner: owner,
      browser: browser, challengePolicy: .stopWithoutReplay,
      record: { record(endpoint, kind: kind, items: items, failure: $0, status: $1) },
      build: { try .graphQL(endpoint, payload: payload, headers: headers) },
      decode: { envelope in
        guard let data = envelope.data else { throw PublishingError.rejected }
        try confirm(data)
      })
  }

  private func record(
    _ endpoint: PipelineEndpoint, kind: String, items: Int, failure: (any Error)?, status: Int?
  ) {
    sender.recordPinning(
      contractID: endpoint.key.contractID, kind: kind, items: items, failure: failure,
      status: status)
  }
}
