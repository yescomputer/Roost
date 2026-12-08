import Foundation
import RoostContracts
public import RoostDomain
public import RoostIdentity
import RoostNetworking
import RoostPlatform
import RoostProtocol

public struct LiveSearchLanguages: SearchLanguageReading {
  let sender: LiveRequestSender
  public init(context: LiveRequestContext) { sender = context.sender }
  public func languages(owner: AccountRef) async throws -> [SupportedLanguage] {
    guard let browser = await sender.service.browserProfile(for: owner),
      let profile = try ReviewedTimelineCatalog.profile(
        EndpointRegistry.bundled.reviewed(.rweb079Web1), browser: browser,
        maximumRedirectHops: 0, maximumAttempts: 2, values: { _ in [:] })
    else { throw PostManagementError.unavailable }
    let payload = try profile.payload(
      TimelinePageRequest(
        query: QueryIdentity(account: owner.id, timeline: .search), direction: .refresh, cursor: nil
      ))
    return try await sender.send(
      profile.endpoint, bearer: profile.bearer, transactionIDs: profile.transactionIDs,
      owner: owner, browser: browser, challengePolicy: .recoverAndReplay,
      record: { failure, status in
        sender.recordSettings(
          contractID: "RWEB-079", action: "search-languages-read", failure: failure, status: status)
      },
      build: { try .graphQL(profile.endpoint, payload: payload, headers: profile.requestHeaders) },
      decode: { envelope in
        guard envelope.error.transportStatus == 200, envelope.error.serviceErrors.isEmpty,
          envelope.error.decodeIssues.isEmpty, let data = envelope.data
        else { throw RequestFailure.envelope(envelope.error) }
        return try SupportedLanguage.decode(data)
      })
  }
}
