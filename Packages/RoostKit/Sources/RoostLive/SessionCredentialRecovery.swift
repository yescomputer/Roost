public import Foundation
import RoostDomain
public import RoostIdentity
import RoostNetworking
public import RoostPlatform

/// Classifies transport and service errors into recoverable CSRF issues versus confirmed expired
/// credentials. Transient offline, timeout, rate-limit, server, challenge and ownership failures
/// always return `nil` so they never quarantine a healthy account.
public enum SessionAuthClassification {
  public static func reason(for error: any Error) -> SessionAuthReason? {
    if case RequestFailure.missingCSRF = error { return .missingCSRF }
    if let material = error as? WebClientMaterialError {
      switch material {
      case .sessionExpired, .accountMismatch: return .expiredToken
      default: return nil
      }
    }
    guard case RequestFailure.envelope(let envelope) = error,
      envelope.transportFailure == nil
    else { return nil }
    let codes = Set(envelope.serviceErrors.compactMap(\.code))
    if !codes.isDisjoint(with: [32, 89, 215]) { return .invalidCredentials }
    if envelope.transportStatus == 403, codes.contains(353) { return .csrfMismatch }
    if envelope.transportStatus == 401 { return .unconfirmedUnauthorized }
    return nil
  }
}

/// Coordinates per-account CSRF refreshes and confirmed session expiry transitions.
public protocol SessionCredentialRecovering: Sendable {
  func ensureCSRF(for owner: AccountRef, profile: BrowserProfile) async throws
  func recover(
    owner: AccountRef, profile: BrowserProfile, reason: SessionAuthReason,
    observedRevision: UInt64?
  ) async throws -> Bool
  func confirmExpired(owner: AccountRef, reason: SessionAuthReason) async
}

/// Coalesces concurrent CSRF / session-recovery reads per account session so multiple failing
/// requests share a single `https://x.com/home` fetch, persist any rotated `ct0` via Keychain,
/// and mark the account expired only when the server confirms the session is no longer valid.
public actor SessionCredentialRecovery: SessionCredentialRecovering {
  private typealias Delivery = AsyncStream<Result<Bool, any Error>>
  private struct Subscription {
    let flightID: UUID
    let waiterID: UUID
    let stream: Delivery
  }
  private struct Flight {
    let owner: AccountRef
    let task: Task<Void, Never>
    var waiters: [UUID: Delivery.Continuation] = [:]
  }

  private let service: AccountService
  private let refreshHome: @Sendable (AccountRef, BrowserProfile) async throws -> Void
  private let origin: URL
  private var activeFlights: [AccountRef: UUID] = [:]
  private var flights: [UUID: Flight] = [:]
  private var lastRecoveredRevision: [AccountRef: UInt64] = [:]

  public init(
    service: AccountService,
    refreshHome: @escaping @Sendable (AccountRef, BrowserProfile) async throws -> Void,
    origin: URL = URL(string: "https://x.com/")!
  ) {
    self.service = service
    self.refreshHome = refreshHome
    self.origin = origin
  }

  public init(
    service: AccountService, webClient: WebClientMaterialCache
  ) {
    self.init(
      service: service,
      refreshHome: { owner, profile in
        _ = try await webClient.refreshHomePage(owner: owner, profile: profile)
      })
  }

  public func ensureCSRF(for owner: AccountRef, profile: BrowserProfile) async throws {
    if await service.hasUsableCSRF(for: owner, origin: origin) { return }
    let status = await service.sessionStatus(for: owner.id)
    guard status == .ready else { throw AccountServiceError.notReady }
    let recovered = try await recover(
      owner: owner, profile: profile, reason: .missingCSRF, observedRevision: nil)
    if !recovered { throw WebClientMaterialError.sessionExpired }
  }

  public func recover(
    owner: AccountRef, profile: BrowserProfile, reason: SessionAuthReason,
    observedRevision: UInt64?
  ) async throws -> Bool {
    try Task.checkCancellation()
    guard reason.isRecoverable else {
      await confirmExpired(owner: owner, reason: reason)
      return false
    }
    if let observedRevision,
      let latest = lastRecoveredRevision[owner], latest > observedRevision,
      await service.hasUsableCSRF(for: owner, origin: origin)
    {
      return true
    }
    return try await receive(subscribe(owner: owner, profile: profile, reason: reason))
  }

  public func confirmExpired(owner: AccountRef, reason: SessionAuthReason) async {
    if let id = activeFlights.removeValue(forKey: owner) {
      flights[id]?.task.cancel()
    }
    lastRecoveredRevision.removeValue(forKey: owner)
    await service.markSessionExpired(owner, failure: .authTokenExpired, reason: reason)
  }

  private func subscribe(
    owner: AccountRef, profile: BrowserProfile, reason: SessionAuthReason
  ) -> Subscription {
    let id: UUID
    if let current = activeFlights[owner] {
      id = current
    } else {
      id = UUID()
      let task = startFlight(id: id, owner: owner, profile: profile, reason: reason)
      activeFlights[owner] = id
      flights[id] = Flight(owner: owner, task: task)
    }
    let waiter = UUID()
    let channel = Delivery.makeStream(bufferingPolicy: .bufferingNewest(1))
    flights[id]?.waiters[waiter] = channel.continuation
    return Subscription(flightID: id, waiterID: waiter, stream: channel.stream)
  }

  private func receive(_ subscription: Subscription) async throws -> Bool {
    var iterator = subscription.stream.makeAsyncIterator()
    guard let result = await iterator.next() else {
      let id = subscription.flightID
      if var flight = flights[id] {
        flight.waiters.removeValue(forKey: subscription.waiterID)
        if flight.waiters.isEmpty {
          if activeFlights[flight.owner] == id { activeFlights.removeValue(forKey: flight.owner) }
          flights.removeValue(forKey: id)?.task.cancel()
        } else {
          flights[id] = flight
        }
      }
      throw CancellationError()
    }
    try Task.checkCancellation()
    return try result.get()
  }

  private nonisolated func startFlight(
    id: UUID, owner: AccountRef, profile: BrowserProfile, reason: SessionAuthReason
  ) -> Task<Void, Never> {
    Task { [weak self] in
      guard let self else { return }
      let outcome = await self.runRecovery(owner: owner, profile: profile, reason: reason)
      await self.finishFlight(id: id, result: outcome)
    }
  }

  private nonisolated func runRecovery(
    owner: AccountRef, profile: BrowserProfile, reason: SessionAuthReason
  ) async -> Result<Bool, any Error> {
    await service.recordSessionRecovery(started: true, reason: reason)
    do {
      try Task.checkCancellation()
      try await refreshHome(owner, profile)
      if await service.hasUsableCSRF(for: owner, origin: origin) {
        await service.recordSessionRecovery(started: false, reason: reason)
        return .success(true)
      }
      await service.markSessionExpired(owner, failure: .authTokenExpired, reason: .expiredToken)
      return .success(false)
    } catch let error as WebClientMaterialError
      where error == .sessionExpired || error == .accountMismatch
    {
      await service.markSessionExpired(owner, failure: .authTokenExpired, reason: .expiredToken)
      return .success(false)
    } catch RequestFailure.processing(.authentication) {
      await service.markSessionExpired(owner, failure: .authTokenExpired, reason: .expiredToken)
      return .success(false)
    } catch {
      return .failure(error)
    }
  }

  private func finishFlight(id: UUID, result: Result<Bool, any Error>) async {
    guard let flight = flights.removeValue(forKey: id) else { return }
    if activeFlights[flight.owner] == id { activeFlights.removeValue(forKey: flight.owner) }
    if case .success(true) = result, let revision = await service.cookieRevision(for: flight.owner)
    {
      lastRecoveredRevision[flight.owner] = revision
    }
    for waiter in flight.waiters.values {
      waiter.yield(result)
      waiter.finish()
    }
  }
}
