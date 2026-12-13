public import RoostDomain
public import RoostIdentity
public import RoostNetworking
public import RoostPlatform

/// Shared request dependencies for one application assembly. Captures no account, lease or
/// credentials: every operation obtains and revalidates its owner through `AccountService`.
/// Material bootstrap builds its providers first, then supplies this value to live services.
public struct LiveRequestContext: Sendable {
  let sender: LiveRequestSender
  let challenges: ChallengeCoordinator
  public let observations: RequestObservationClock

  #if DEBUG
    public init(
      service: AccountService, pipeline: RequestPipeline,
      challenges: ChallengeCoordinator = ChallengeCoordinator(),
      webClient: (any WebClientMaterialProviding)? = nil,
      transactions: (any TransactionStamping)? = nil,
      credentialRecovery: (any SessionCredentialRecovering)? = nil,
      responses: (@Sendable (String, JSONValue) -> Void)? = nil, report: ProbeReporter? = nil,
      observations: RequestObservationClock? = nil
    ) {
      sender = LiveRequestSender(
        service: service, pipeline: pipeline, challenges: challenges, webClient: webClient,
        transactions: transactions, credentialRecovery: credentialRecovery, responses: responses,
        report: report, observations: observations
      )
      self.challenges = challenges
      self.observations = observations ?? service.observations
    }

    /// Protocol families can omit web or transaction material while retaining the same account
    /// service, pipeline, challenge coordinator and response observer.
    public func usingMaterial(
      webClient: (any WebClientMaterialProviding)?, transactions: (any TransactionStamping)?
    ) -> Self {
      Self(
        service: sender.service, pipeline: sender.pipeline, challenges: challenges,
        webClient: webClient, transactions: transactions,
        credentialRecovery: sender.credentialRecovery, responses: sender.responses,
        report: sender.report, observations: observations)
    }
  #else
    public init(
      service: AccountService, pipeline: RequestPipeline,
      challenges: ChallengeCoordinator = ChallengeCoordinator(),
      webClient: (any WebClientMaterialProviding)? = nil,
      transactions: (any TransactionStamping)? = nil,
      credentialRecovery: (any SessionCredentialRecovering)? = nil,
      observations: RequestObservationClock? = nil
    ) {
      sender = LiveRequestSender(
        service: service, pipeline: pipeline, challenges: challenges, webClient: webClient,
        transactions: transactions, credentialRecovery: credentialRecovery,
        observations: observations)
      self.challenges = challenges
      self.observations = observations ?? service.observations
    }

    /// Protocol families can omit web or transaction material while retaining the same account
    /// service, pipeline, challenge coordinator and response observer.
    public func usingMaterial(
      webClient: (any WebClientMaterialProviding)?, transactions: (any TransactionStamping)?
    ) -> Self {
      Self(
        service: sender.service, pipeline: sender.pipeline, challenges: challenges,
        webClient: webClient, transactions: transactions,
        credentialRecovery: sender.credentialRecovery, observations: observations)
    }
  #endif
}
