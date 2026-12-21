import Foundation
import RoostContracts
public import RoostDomain
public import RoostIdentity
import RoostNetworking
import RoostPlatform
import RoostProtocol

/// The posting account's claims from `GetUserClaims` (`RWEB-100`), read fresh each time, judged
/// under the feature configuration of the account's home page. That page is the one Roost already
/// holds for the account's web client material (`X-WEB-03`, checked against the session user),
/// so the configuration costs no request of its own.
public struct LiveComposeCapabilities: ComposeCapabilitiesReading {
  let sender: LiveRequestSender
  public init(context: LiveRequestContext) { sender = context.sender }

  public func read(owner: AccountRef) async throws -> ComposeCapabilityInputs {
    guard let browser = await sender.service.browserProfile(for: owner),
      let pages = sender.webClient as? any WebClientPageLoading, pages.verifiesSessionUser,
      let profile = try ReviewedTimelineCatalog.profile(
        EndpointRegistry.bundled.reviewed(.rweb100Web1), browser: browser,
        maximumRedirectHops: 0, maximumAttempts: 2, values: { _ in [:] })
    else { throw ComposeCapabilitiesError.unavailable }
    let payload = try profile.payload(
      TimelinePageRequest(
        query: QueryIdentity(account: owner.id, timeline: .home), direction: .refresh, cursor: nil))
    let claims = try await sender.send(
      profile.endpoint, bearer: profile.bearer, transactionIDs: profile.transactionIDs,
      owner: owner, browser: browser, challengePolicy: .recoverAndReplay,
      record: { failure, status in
        sender.recordSettings(
          contractID: "RWEB-100", action: "account-claims-read", failure: failure, status: status)
      },
      build: { try .graphQL(profile.endpoint, payload: payload, headers: profile.requestHeaders) },
      decode: { envelope in
        guard envelope.error.transportStatus == 200, envelope.error.serviceErrors.isEmpty,
          envelope.error.decodeIssues.isEmpty, let data = envelope.data
        else { throw RequestFailure.envelope(envelope.error) }
        return try ComposeAccountClaims.decode(data)
      })
    try Task.checkCancellation()
    let page = try await pages.homePage(owner: owner, profile: browser)
    guard let config = WebClientDocument.featureConfig(in: page) else {
      throw ComposeCapabilitiesError.configurationUnrecognized
    }
    return ComposeCapabilityInputs(owner: owner, claims: claims, config: config)
  }
}
