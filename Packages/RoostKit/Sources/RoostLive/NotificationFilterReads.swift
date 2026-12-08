import Foundation
import RoostContracts
public import RoostDomain
public import RoostIdentity
import RoostNetworking
import RoostPlatform
import RoostProtocol

public struct LiveNotificationFilterReads: Sendable {
  let sender: LiveRequestSender
  public init(context: LiveRequestContext) { sender = context.sender }
  public func keywords(owner: AccountRef, fresh: Bool = true) async throws
    -> NotificationFilterRead<[MutedKeyword]>
  {
    try await read(.rweb086Web1, owner: owner, fresh: fresh, decode: MutedKeyword.list)
  }
  public func discouraged(owner: AccountRef) async throws -> NotificationFilterRead<[String]> {
    try await read(.rweb087Web1, owner: owner, decode: NotificationFilterWire.discouraged)
  }
  public func advanced(owner: AccountRef, fresh: Bool = true) async throws
    -> NotificationFilterRead<AdvancedNotificationFilters>
  {
    try await read(
      .xRest23Web1, owner: owner, fresh: fresh,
      decode: AdvancedNotificationFilters.decode)
  }
  public func quality(owner: AccountRef, fresh: Bool = true) async throws
    -> NotificationFilterRead<Bool>
  {
    try await read(
      .xRest01Web1, owner: owner, fresh: fresh, decode: QualityFilterSetting.parse)
  }
  public func joined(owner: AccountRef) async throws -> NotificationFilterRead<[JoinedCommunity]> {
    try await read(.rweb092Web1, owner: owner, decode: JoinedCommunity.inventory)
  }
  public func community(_ id: String, owner: AccountRef) async throws
    -> NotificationFilterRead<CommunityNotificationSettings>
  {
    // The caller chose the community from the joined directory it already read; X answers a
    // community the account left with its own error.
    guard await sender.service.browserProfile(for: owner) != nil else {
      throw NotificationFilterError.unavailable
    }
    let lease = try await sender.service.beginRequest(owner: owner, scope: .page)
    do {
      let result = try await read(
        .rweb091Web1, owner: owner,
        values: ["communityId": .string(id)],
        decode: { try CommunityNotificationSettings.decode($0, communityID: id) })
      try await sender.service.validateRequest(lease)
      try Task.checkCancellation()
      await sender.service.finishRequest(lease)
      return result
    } catch {
      await sender.service.finishRequest(lease)
      throw error
    }
  }

  func read<Value: Sendable & Equatable>(
    _ identifier: EndpointID, owner: AccountRef, fresh: Bool = true,
    values: [String: JSONValue] = [:], decode: @escaping @Sendable (JSONValue) throws -> Value
  ) async throws -> NotificationFilterRead<Value> {
    guard let browser = await sender.service.browserProfile(for: owner),
      let record = EndpointRegistry.bundled.reviewed(identifier), let base = record.baseURL
    else { throw NotificationFilterError.unavailable }
    let graphQL = record.operationID != nil
    let endpoint: PipelineEndpoint
    let build: @Sendable () throws -> URLRequest
    if graphQL {
      guard
        let profile = try ReviewedTimelineCatalog.profile(
          record, browser: browser,
          maximumRedirectHops: 0, maximumAttempts: 2, values: { _ in values })
      else { throw NotificationFilterError.unavailable }
      endpoint = profile.endpoint
      let payload = try profile.payload(
        TimelinePageRequest(
          query: QueryIdentity(account: owner.id, timeline: .home), direction: .refresh, cursor: nil
        ))
      build = { try .graphQL(profile.endpoint, payload: payload, headers: profile.requestHeaders) }
    } else {
      endpoint = try ReviewedTypeaheadCatalog.make(record, url: base, browser: browser).endpoint
      var parts = URLComponents(url: base, resolvingAgainstBaseURL: false)
      parts?.queryItems = record.queryItems.isEmpty ? nil : record.queryItems
      guard let url = parts?.url else { throw NotificationFilterError.unavailable }
      build = { URLRequest(url: url) }
    }
    return try await sender.send(
      endpoint, bearer: .webClient,
      transactionIDs: record.transactionID == .required, owner: owner, browser: browser,
      readNotBefore: fresh ? .now : nil,
      challengePolicy: .recoverAndReplay,
      record: { failure, status in
        sender.recordSettings(
          contractID: record.contractID, action: "notification-filter-read", failure: failure,
          status: status)
      }, build: build,
      decode: { envelope in
        guard envelope.error.transportStatus == 200, envelope.error.serviceErrors.isEmpty,
          envelope.error.decodeIssues.isEmpty, let data = envelope.data
        else { throw RequestFailure.envelope(envelope.error) }
        return NotificationFilterRead(value: try decode(data), observation: envelope.observation)
      })
  }
}
