import RoostApplication
import RoostDomain
import RoostIdentity
import RoostLive
import RoostNetworking
import RoostPlatform
import RoostUI

/// Request dependencies can start before preferences, reading stores and cached pages open.
@MainActor final class ReadingAssemblyRequests {
  let challenges = ChallengeCenter()
  let webClient: WebClientMaterialCache
  let transactions: BrowserMaterialCache<LiveTransactionGenerator>
  let requests: LiveRequestContext
  let plainRequests: LiveRequestContext
  let pollRequests: LiveRequestContext
  private let service: AccountService
  private let prewarmsLiveSession: Bool

  init(
    service: AccountService, configuration: ReadingConfiguration,
    pages: (any WebClientPageLoading)? = nil
  ) throws {
    self.service = service
    prewarmsLiveSession = configuration.backend.prewarmsLiveSession
    let transport: any HTTPTransport = DeferredHTTPTransport { try URLSessionTransport() }
    let pipeline = try configuration.backend.makePipeline(transport: transport)
    let expire: @Sendable (AccountRef) async -> Void = { [service] owner in
      await service.markSessionExpired(owner, failure: .authTokenExpired)
    }
    #if DEBUG
      let hooks = configuration.observations
      let webClient = WebClientMaterialCache(
        pages: pages
          ?? LiveWebClientPages(
            service: service, pipeline: pipeline, transport: transport, report: hooks.report),
        report: hooks.report, onSessionExpired: expire)
      self.webClient = webClient
      transactions = BrowserMaterialCache(generator: LiveTransactionGenerator(pages: webClient))
      let credentialRecovery =
        configuration.backend.mode.isLive
        ? SessionCredentialRecovery(service: service, webClient: webClient) : nil
      requests = LiveRequestContext(
        service: service, pipeline: pipeline,
        challenges: challenges.coordinator, webClient: webClient, transactions: transactions,
        credentialRecovery: credentialRecovery,
        responses: hooks.responses, report: hooks.report)
    #else
      let webClient = WebClientMaterialCache(
        pages: pages
          ?? LiveWebClientPages(service: service, pipeline: pipeline, transport: transport),
        onSessionExpired: expire)
      self.webClient = webClient
      transactions = BrowserMaterialCache(generator: LiveTransactionGenerator(pages: webClient))
      let credentialRecovery =
        configuration.backend.mode.isLive
        ? SessionCredentialRecovery(service: service, webClient: webClient) : nil
      requests = LiveRequestContext(
        service: service, pipeline: pipeline,
        challenges: challenges.coordinator, webClient: webClient, transactions: transactions,
        credentialRecovery: credentialRecovery)
    #endif
    plainRequests = requests.usingMaterial(webClient: webClient, transactions: nil)
    pollRequests = requests.usingMaterial(
      webClient: configuration.backend.mode.isLive ? webClient : nil, transactions: nil)
  }

  func synchronize(_ snapshot: SessionSnapshot) async {
    let owner =
      prewarmsLiveSession
      ? snapshot.accounts.first { $0.id == snapshot.activeAccount && $0.status == .ready }?
        .reference
      : nil
    await webClient.activate(
      owner, profile: owner.flatMap { service.browserProfile(for: $0) }, revision: snapshot.revision
    )
  }
}
