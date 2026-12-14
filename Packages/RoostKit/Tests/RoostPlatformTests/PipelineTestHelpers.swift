import Foundation
import RoostDomain
import RoostIdentity
import RoostPlatform
import RoostTestSupport
import Synchronization
import Testing

@testable import RoostLive
@testable import RoostNetworking

/// Web client material that is always ready: the given token and script for whichever account
/// asks, naming that account as the page's signed-in user unless `namesSessionUser` is false.
struct StaticWebClientMaterial: WebClientMaterialProviding {
  var bearer = "SYNTHETIC-WEB"
  var namesSessionUser = true
  var scriptURL = URL(string: "https://abs.twimg.com/responsive-web/client-web/main.0a.js")!
  func material(for owner: AccountRef, profile: BrowserProfile) async throws -> WebClientMaterial {
    WebClientMaterial(
      bearer: bearer, sessionUserID: namesSessionUser ? owner.id.userID : nil,
      scriptURL: scriptURL)
  }
  func discard(_ account: AccountID) async {}
}

/// A pipeline over `transport` that admits every endpoint, with room for many requests and a
/// fixed retry jitter.
func scriptedPipeline(_ transport: any HTTPTransport) throws -> RequestPipeline {
  let clock = MonotonicRequestClock()
  return RequestPipeline(
    transport: transport,
    scheduler: try RequestScheduler(maximumRequests: 100, maximumPerOrigin: 20, clock: clock),
    clock: clock, gate: OpenGate(),
    random: { 0.5 })
}

/// Transaction IDs from `SyntheticTransactions`, counting material fetches per account.
func syntheticTransactionCache() -> BrowserMaterialCache<SyntheticTransactions> {
  BrowserMaterialCache(generator: SyntheticTransactions(fetches: MaterialFetches()))
}

/// A request context over `transport` whose web client material and transaction IDs fail as
/// `fault` says. The material is ready unless another provider is given.
func postActionContext(
  _ accounts: AccountService, transport: any HTTPTransport, fault: PostActionFault = .none,
  maximumRequests: Int = 60, maximumPerOrigin: Int = 8,
  webClient: (any WebClientMaterialProviding)? = nil
) throws -> LiveRequestContext {
  let material: any WebClientMaterialProviding
  if let webClient {
    material = webClient
  } else {
    let ready = PostActionTestMaterial(fault)
    ready.ready.withLock { $0 = true }
    material = ready
  }
  return LiveRequestContext(
    service: accounts,
    pipeline: RequestPipeline(
      transport: transport,
      scheduler: try RequestScheduler(
        maximumRequests: maximumRequests, maximumPerOrigin: maximumPerOrigin)),
    webClient: material,
    transactions: BrowserMaterialCache(generator: PostActionTestTransactions(fault: fault)))
}

/// Ready post action material that holds its next read, once armed, until the test releases it.
final class HeldWebClientMaterial: WebClientMaterialProviding, Sendable {
  private let base = PostActionTestMaterial(.none)
  private let armed = Mutex(false)
  let held = TestEvents<Void>()
  let release = TestSuspension()
  init() { base.ready.withLock { $0 = true } }
  func arm() { armed.withLock { $0 = true } }
  func material(for owner: AccountRef, profile: BrowserProfile) async throws -> WebClientMaterial {
    let shouldHold = armed.withLock { flag in
      guard flag else { return false }
      flag = false
      return true
    }
    if shouldHold {
      held.send(())
      try await release.wait()
    }
    return try await base.material(for: owner, profile: profile)
  }
  func discard(_ account: AccountID) async {
    await base.discard(account)
  }
}

extension TimelineLoadTicket {
  /// The cookie lease a web read for `account` delivers with this ticket's page; it keeps the
  /// ticket's request ID only when `sameRequest` is set.
  func cookieLease(_ account: AccountRef, revision: UInt64 = 1, sameRequest: Bool = false)
    -> RequestLease
  {
    RequestLease(
      credential: CredentialRef(
        account: account, audience: .xWeb, mode: .cookie, revision: revision),
      queryGeneration: generation, requestID: sameRequest ? requestID : UUID())
  }
}

extension TimelineStore {
  /// Installs a delivered page the way a reader does: the source validates the lease (unless
  /// `validating` is false), the store commits, and the lease is released. When validation or
  /// the commit fails, the lease is not released.
  nonisolated func commit(
    _ delivery: TimelineReadDelivery, ticket: TimelineLoadTicket,
    from source: some TimelineDataSource, validating: Bool = true
  ) async throws {
    if validating { try await source.validate(delivery.lease) }
    try await commit(delivery.batch, ticket: ticket, lease: delivery.lease)
    await source.release(delivery.lease)
  }

  /// Fetches the ticket's page from `source` and installs it.
  nonisolated func commitFetched(
    _ ticket: TimelineLoadTicket, from source: some TimelineDataSource, validating: Bool = true
  ) async throws {
    try await commit(
      try await source.fetch(ticket), ticket: ticket, from: source, validating: validating)
  }
}
