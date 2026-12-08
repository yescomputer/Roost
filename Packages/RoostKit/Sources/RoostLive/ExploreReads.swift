import Foundation
import RoostContracts
public import RoostDomain
public import RoostIdentity
import RoostNetworking
import RoostPlatform
import RoostProtocol

public struct LiveExploreReads: ExploreDiscovering {
  let sender: LiveRequestSender
  public init(context: LiveRequestContext) { sender = context.sender }

  public func settings(owner: AccountRef, fresh: Bool = true) async throws
    -> ExploreRead<ExploreSettings>
  {
    try await read(.xRest30Web1, owner: owner, fresh: fresh, decode: ExploreSettings.decode)
  }

  public func overview(owner: AccountRef) async throws -> ExploreRead<ExploreOverview> {
    try await read(
      .rweb093Web1, owner: owner, values: ["cursor": .string("")],
      decode: ExploreOverview.decode)
  }
  public func story(_ id: String, owner: AccountRef) async throws -> ExploreRead<ExploreStory> {
    guard ExploreWire.identifier(id) else { throw ExploreError.staleTarget }
    return try await read(
      .rweb095Web1, owner: owner, values: ["trendId": .string(id)],
      decode: { try ExploreStory.decode($0, id: id) })
  }
  public func locations(prefix: String, owner: AccountRef) async throws -> ExploreRead<
    [ExploreLocation]
  > {
    guard prefix.utf8.count <= 1024,
      !prefix.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    else { throw ExploreError.unavailable }
    return try await read(
      .rweb097Web1, owner: owner, query: [URLQueryItem(name: "prefix", value: prefix)],
      decode: ExploreLocation.decode)
  }

  func read<Value: Sendable & Equatable>(
    _ identifier: EndpointID, owner: AccountRef, fresh: Bool = true,
    values: [String: JSONValue] = [:], query: [URLQueryItem]? = nil,
    decode: @escaping @Sendable (JSONValue) throws -> Value
  ) async throws -> ExploreRead<Value> {
    guard let browser = await sender.service.browserProfile(for: owner),
      let record = EndpointRegistry.bundled.reviewed(identifier), let url = record.baseURL
    else { throw ExploreError.unavailable }
    let endpoint: PipelineEndpoint
    let build: @Sendable () throws -> URLRequest
    if record.operationID != nil {
      guard
        let profile = try ReviewedTimelineCatalog.profile(
          record, browser: browser, maximumRedirectHops: 0, maximumAttempts: 2,
          values: { _ in values })
      else { throw ExploreError.unavailable }
      endpoint = profile.endpoint
      let payload = try profile.payload(
        TimelinePageRequest(
          query: QueryIdentity(account: owner.id, timeline: .explore), direction: .refresh,
          cursor: nil))
      build = { try .graphQL(profile.endpoint, payload: payload, headers: profile.requestHeaders) }
    } else {
      endpoint = try ReviewedTypeaheadCatalog.make(record, url: url, browser: browser).endpoint
      var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
      let items = query ?? record.queryItems
      parts?.percentEncodedQuery =
        items.isEmpty
        ? nil
        : items.map {
          PercentEncoding.encode($0.name) + "=" + PercentEncoding.encode($0.value ?? "")
        }.joined(separator: "&")
      guard let target = parts?.url else { throw ExploreError.unavailable }
      build = { URLRequest(url: target) }
    }
    return try await sender.send(
      endpoint, bearer: .webClient, transactionIDs: record.transactionID == .required,
      owner: owner, browser: browser, readNotBefore: fresh ? .now : nil,
      challengePolicy: .recoverAndReplay,
      record: { failure, status in
        sender.recordSettings(
          contractID: record.contractID, action: "explore-read", failure: failure, status: status)
      }, build: build,
      decode: { envelope in
        guard envelope.error.transportStatus == 200, envelope.error.serviceErrors.isEmpty,
          envelope.error.decodeIssues.isEmpty, let data = envelope.data
        else { throw RequestFailure.envelope(envelope.error) }
        return ExploreRead(value: try decode(data), observation: envelope.observation)
      })
  }
}
