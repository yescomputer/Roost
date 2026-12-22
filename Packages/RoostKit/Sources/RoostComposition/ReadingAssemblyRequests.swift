import Foundation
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
  private let sessionVerifier:
    (@Sendable (AccountRef, BrowserProfile, String) async throws -> String?)?
  private var verifierConfigured = false

  init(
    service: AccountService, configuration: ReadingConfiguration, cacheRoot: URL? = nil,
    pages: (any WebClientPageLoading)? = nil
  ) throws {
    self.service = service
    prewarmsLiveSession = configuration.backend.prewarmsLiveSession
    let facts = WebScriptFacts(directory: cacheRoot)
    let transport: any HTTPTransport = DeferredHTTPTransport { try URLSessionTransport() }
    let pipeline = try configuration.backend.makePipeline(transport: transport)
    let expire: @Sendable (AccountRef) async -> Void = { [service] owner in
      await service.markSessionExpired(owner, failure: .authTokenExpired)
    }
    let updateIdentity: @Sendable (AccountRef, WebClientSessionIdentity) async -> Void = {
      [service] owner, identity in
      await service.updateAccountIdentity(
        for: owner, displayName: identity.displayName, username: identity.username)
    }
    #if DEBUG
      let hooks = configuration.observations
      let livePages = LiveWebClientPages(
        service: service, pipeline: pipeline, transport: transport, report: hooks.report)
      let webClient = WebClientMaterialCache(
        pages: pages ?? livePages, facts: facts,
        report: hooks.report, onSessionExpired: expire, onSessionIdentity: updateIdentity)
      self.webClient = webClient
      let transactions = BrowserMaterialCache(
        generator: LiveTransactionGenerator(pages: webClient, facts: facts))
      self.transactions = transactions
      let verifyLive: @Sendable (AccountRef, BrowserProfile, String) async throws -> String? = {
        [livePages, transactions] owner, profile, bearer in
        try await livePages.verifyAccountSession(
          owner: owner, profile: profile, bearer: bearer, transactions: transactions)
      }
      sessionVerifier = pages == nil ? verifyLive : nil
      let credentialRecovery =
        configuration.backend.mode.isLive
        ? SessionCredentialRecovery(service: service, webClient: webClient) : nil
      requests = LiveRequestContext(
        service: service, pipeline: pipeline,
        challenges: challenges.coordinator, webClient: webClient, transactions: transactions,
        credentialRecovery: credentialRecovery,
        responses: hooks.responses, report: hooks.report)
    #else
      let livePages = LiveWebClientPages(
        service: service, pipeline: pipeline, transport: transport)
      let webClient = WebClientMaterialCache(
        pages: pages ?? livePages, facts: facts,
        onSessionExpired: expire, onSessionIdentity: updateIdentity)
      self.webClient = webClient
      let transactions = BrowserMaterialCache(
        generator: LiveTransactionGenerator(pages: webClient, facts: facts))
      self.transactions = transactions
      let verifyLive: @Sendable (AccountRef, BrowserProfile, String) async throws -> String? = {
        [livePages, transactions] owner, profile, bearer in
        try await livePages.verifyAccountSession(
          owner: owner, profile: profile, bearer: bearer, transactions: transactions)
      }
      sessionVerifier = pages == nil ? verifyLive : nil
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
    if !verifierConfigured {
      verifierConfigured = true
      await webClient.configureSessionVerifier(sessionVerifier)
    }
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
