public import Foundation
import OSLog
import RoostContracts
import RoostDomain
public import RoostIdentity
public import RoostNetworking
public import RoostPlatform
import Synchronization

/// One `Script` interval per web client script download, for Instruments: `timingSummary` only.
private let scriptSignposter = OSSignposter(
  subsystem: RoostAppIdentity.namespace, category: "network")

/// What Roost reads from X's own web client for an account: the public web client token that
/// its script sends as `Authorization`, and the user ID of the session the page was served
/// for. The token is kept in memory only; it never ships in the app or reaches a log.
public struct WebClientMaterial: Sendable, CustomStringConvertible {
  public let bearer: String
  /// The signed-in user the home page reports, when the page carries it.
  public let sessionUserID: String?
  public let scriptURL: URL
  public var description: String { "WebClientMaterial([redacted])" }
}

/// Loads the web client resources material is read from.
public protocol WebClientPageLoading: Sendable {
  /// The account's home page, requested with its own Cookie and browser profile.
  func homePage(owner: AccountRef, profile: BrowserProfile) async throws -> String
  /// A public script of the web client, requested without credentials.
  func script(_ url: URL, profile: BrowserProfile) async throws -> String
  /// True when `homePage` already refuses a page whose initial state names another user, so a
  /// caller need not parse the initial state again.
  var verifiesSessionUser: Bool { get }
}

extension WebClientPageLoading {
  public var verifiesSessionUser: Bool { false }
}

public protocol WebClientMaterialProviding: Sendable {
  func material(for owner: AccountRef, profile: BrowserProfile) async throws -> WebClientMaterial
  func discard(_ account: AccountID) async
}

/// Material per account session and browser headers, kept only in memory for a bounded time.
/// The home document is shared with transaction material. A page served for another user is
/// refused outright, so requests cannot run under someone else's session.
public actor WebClientMaterialCache: WebClientMaterialProviding, WebClientPageLoading {
  /// Every page this cache serves was checked against the account's session user when read.
  public nonisolated var verifiesSessionUser: Bool { true }
  private struct Key: Hashable, Sendable {
    let owner: AccountRef
    let version: Int
    let userAgent: String
    let acceptLanguage: String

    init(owner: AccountRef, profile: BrowserProfile) {
      self.owner = owner
      version = profile.version
      userAgent = profile.userAgent
      acceptLanguage = profile.acceptLanguage
    }
  }
  private struct Contents: Sendable {
    let page: String
    let material: WebClientMaterial
    let identity: WebClientSessionIdentity?
  }
  private struct Entry: Sendable {
    let id: UUID
    let fetchedAt: ContinuousClock.Instant
    let contents: Contents
  }
  private typealias Delivery = AsyncStream<Result<Entry, any Error>>
  private struct Subscription {
    let flightID: UUID
    let waiterID: UUID
    let stream: Delivery
  }
  private struct Flight {
    let key: Key
    let task: Task<Void, Never>
    var waiters: [UUID: Delivery.Continuation] = [:]
  }
  private let pages: any WebClientPageLoading
  private let lifetime: Duration
  private let now: @Sendable () -> ContinuousClock.Instant
  private let onSessionExpired: (@Sendable (AccountRef) async -> Void)?
  private let onSessionIdentity: (@Sendable (AccountRef, WebClientSessionIdentity) async -> Void)?
  private var verifySession:
    (@Sendable (AccountRef, BrowserProfile, String) async throws -> String?)?
  private var entries: [Key: Entry] = [:]
  private var activeFlights: [Key: UUID] = [:]
  private var flights: [UUID: Flight] = [:]
  private var active: Key?
  private var activeRevision: UInt64 = 0
  #if DEBUG
    struct DebugFlightStatistics: Sendable, Equatable {
      let flights: Int
      let waiters: Int
    }
    private let report: ProbeReporter?
    private var flightObserver: (@Sendable (DebugFlightStatistics) -> Void)?

    /// `report` receives a value-free outcome of every read (Debug probes only).
    public init(
      pages: any WebClientPageLoading, lifetime: Duration = .seconds(12 * 3600),
      now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
      report: ProbeReporter? = nil,
      onSessionExpired: (@Sendable (AccountRef) async -> Void)? = nil,
      onSessionIdentity: (@Sendable (AccountRef, WebClientSessionIdentity) async -> Void)? = nil,
      verifySession: (@Sendable (AccountRef, BrowserProfile, String) async throws -> String?)? = nil
    ) {
      self.report = report
      self.pages = pages
      self.lifetime = lifetime
      self.now = now
      self.onSessionExpired = onSessionExpired
      self.onSessionIdentity = onSessionIdentity
      self.verifySession = verifySession
    }

    func observeFlights(_ observer: @escaping @Sendable (DebugFlightStatistics) -> Void) {
      flightObserver = observer
      observer(debugFlightStatistics)
    }

    var debugFlightStatistics: DebugFlightStatistics {
      DebugFlightStatistics(
        flights: activeFlights.count,
        waiters: activeFlights.values.reduce(0) { $0 + (flights[$1]?.waiters.count ?? 0) })
    }

    private func publishFlightStatistics() { flightObserver?(debugFlightStatistics) }

    @concurrent private nonisolated func readContents(owner: AccountRef, profile: BrowserProfile)
      async throws -> Contents
    {
      var scriptFound = false
      var sessionFound = false
      var matches: Bool?
      func record(_ outcome: WebClientMaterialReport.Outcome, bearer: Int? = nil) {
        report?(
          WebClientMaterialReport(
            outcome: outcome, scriptFound: scriptFound, bearerLength: bearer,
            sessionFound: sessionFound, sessionMatchesAccount: matches))
      }
      do {
        let page = try await pages.homePage(owner: owner, profile: profile)
        let identity = WebClientDocument.sessionIdentity(in: page)
        let session = identity?.userID
        sessionFound = session != nil
        matches = session.map { $0 == owner.id.userID }
        if matches == false { throw WebClientMaterialError.accountMismatch }
        let url = try WebClientDocument.mainScript(in: page)
        scriptFound = true
        let bearer = try await readBearer(from: url, profile: profile)
        record(.ready, bearer: bearer.utf8.count)
        return Contents(
          page: page,
          material: WebClientMaterial(bearer: bearer, sessionUserID: session, scriptURL: url),
          identity: identity)
      } catch let error as WebClientMaterialError {
        switch error {
        case .unavailable: record(.unavailable)
        case .missingScript: record(.missingScript)
        case .ambiguousScript: record(.ambiguousScript)
        case .missingBearer: record(.missingBearer)
        case .ambiguousBearer: record(.ambiguousBearer)
        case .accountMismatch: record(.accountMismatch)
        case .sessionExpired: record(.sessionExpired)
        case .scriptFailed: record(.scriptFailed)
        case .superseded: break
        }
        throw error
      } catch let failure as RequestFailure {
        if case .challenged = failure { record(.challenged) } else { record(.requestFailed) }
        throw failure
      } catch {
        // Public script transport can throw a raw URL/transport error before the pipeline.
        // Keep the report value-free; the request report carries its fixed failure category.
        if !Task.isCancelled { record(.requestFailed) }
        throw error
      }
    }
  #else
    public init(
      pages: any WebClientPageLoading, lifetime: Duration = .seconds(12 * 3600),
      now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
      onSessionExpired: (@Sendable (AccountRef) async -> Void)? = nil,
      onSessionIdentity: (@Sendable (AccountRef, WebClientSessionIdentity) async -> Void)? = nil,
      verifySession: (@Sendable (AccountRef, BrowserProfile, String) async throws -> String?)? = nil
    ) {
      self.pages = pages
      self.lifetime = lifetime
      self.now = now
      self.onSessionExpired = onSessionExpired
      self.onSessionIdentity = onSessionIdentity
      self.verifySession = verifySession
    }

    private func publishFlightStatistics() {}

    @concurrent private nonisolated func readContents(owner: AccountRef, profile: BrowserProfile)
      async throws -> Contents
    {
      let page = try await pages.homePage(owner: owner, profile: profile)
      let identity = WebClientDocument.sessionIdentity(in: page)
      let session = identity?.userID
      if let session, session != owner.id.userID { throw WebClientMaterialError.accountMismatch }
      let url = try WebClientDocument.mainScript(in: page)
      let bearer = try await readBearer(from: url, profile: profile)
      return Contents(
        page: page,
        material: WebClientMaterial(bearer: bearer, sessionUserID: session, scriptURL: url),
        identity: identity)
    }
  #endif

  private nonisolated func readBearer(from url: URL, profile: BrowserProfile) async throws -> String
  {
    let entry = try await pages.script(url, profile: profile)
    do {
      return try WebClientDocument.bearer(in: entry)
    } catch .missingBearer {
      guard let startup = try WebClientDocument.startupScript(.main, in: entry, base: url) else {
        throw WebClientMaterialError.missingBearer
      }
      let script = try await pages.script(startup, profile: profile)
      return try WebClientDocument.bearer(in: script)
    }
  }

  private nonisolated func startReadTask(id: UUID, owner: AccountRef, profile: BrowserProfile)
    -> Task<Void, Never>
  {
    Task { [weak self] in
      guard let self else { return }
      let result: Result<Contents, any Error>
      do {
        try Task.checkCancellation()
        result = .success(try await readContents(owner: owner, profile: profile))
      } catch { result = .failure(error) }
      await finishFlight(id: id, result: result)
    }
  }

  public func material(for owner: AccountRef, profile: BrowserProfile) async throws
    -> WebClientMaterial
  {
    try Task.checkCancellation()
    return try await entry(for: owner, profile: profile).contents.material
  }

  public func homePage(owner: AccountRef, profile: BrowserProfile) async throws -> String {
    try Task.checkCancellation()
    return try await entry(for: owner, profile: profile).contents.page
  }

  /// Forces a fresh `X-WEB-03` home read (bypassing the 12-hour cache) so `Set-Cookie` can rotate
  /// `ct0` and confirm whether the saved session is still accepted.
  public func refreshHomePage(owner: AccountRef, profile: BrowserProfile) async throws -> String {
    try Task.checkCancellation()
    let key = Key(owner: owner, profile: profile)
    entries.removeValue(forKey: key)
    return try await receive(subscribe(for: key, profile: profile), for: key).contents.page
  }

  public func script(_ url: URL, profile: BrowserProfile) async throws -> String {
    try await pages.script(url, profile: profile)
  }

  /// Starts the same flight a read awaits, without waiting for the network.
  /// Failure removes the flight; existing waiters receive it and later reads can retry.
  @discardableResult
  public func prewarm(for owner: AccountRef, profile: BrowserProfile) -> Task<Void, Never>? {
    let key = Key(owner: owner, profile: profile)
    guard cached(key) == nil else { return nil }
    // Register synchronously so a reader cancelling before this task starts leaves prewarming alive.
    let subscription = subscribe(for: key, profile: profile)
    let notify = onSessionExpired
    let notifyIdentity = onSessionIdentity
    let verify = verifySession
    return Task {
      do {
        let entry = try await self.receive(subscription, for: key)
        if let identity = entry.contents.identity {
          await notifyIdentity?(owner, identity)
        } else if let verify {
          if let screenName = try await verify(owner, profile, entry.contents.material.bearer) {
            await notifyIdentity?(
              owner,
              WebClientSessionIdentity(
                userID: owner.id.userID, displayName: nil, username: screenName))
          }
        }
      } catch let error as WebClientMaterialError
        where error == .sessionExpired || error == .accountMismatch
      {
        await notify?(owner)
      } catch {}
    }
  }

  public func configureSessionVerifier(
    _ verifier: (@Sendable (AccountRef, BrowserProfile, String) async throws -> String?)?
  ) {
    verifySession = verifier
  }

  /// Activation retains other accounts and removes only this account's older sessions.
  /// Older lifecycle deliveries cannot revive a replaced session.
  public func activate(_ owner: AccountRef?, profile: BrowserProfile?, revision: UInt64) {
    guard revision >= activeRevision else { return }
    activeRevision = revision
    if let owner {
      entries = entries.filter { $0.key.owner.id != owner.id || $0.key.owner == owner }
      cancelFlights { $0.owner.id == owner.id && $0.owner != owner }
    }
    let next = owner.flatMap { owner in profile.map { Key(owner: owner, profile: $0) } }
    guard active != next else { return }
    active = next
    if let owner, let profile { prewarm(for: owner, profile: profile) }
  }

  private func cached(_ key: Key) -> Entry? {
    guard let entry = entries[key], entry.fetchedAt.duration(to: now()) < lifetime else {
      return nil
    }
    return entry
  }

  private func entry(for owner: AccountRef, profile: BrowserProfile) async throws -> Entry {
    let key = Key(owner: owner, profile: profile)
    if let entry = cached(key) { return entry }
    return try await receive(subscribe(for: key, profile: profile), for: key)
  }

  private func subscribe(for key: Key, profile: BrowserProfile) -> Subscription {
    let id: UUID
    if let current = activeFlights[key] {
      id = current
    } else {
      id = UUID()
      let task = startReadTask(id: id, owner: key.owner, profile: profile)
      activeFlights[key] = id
      flights[id] = Flight(key: key, task: task)
    }
    let waiter = UUID()
    let channel = Delivery.makeStream(bufferingPolicy: .bufferingNewest(1))
    flights[id]?.waiters[waiter] = channel.continuation
    publishFlightStatistics()
    return Subscription(flightID: id, waiterID: waiter, stream: channel.stream)
  }

  private func receive(_ subscription: Subscription, for key: Key) async throws -> Entry {
    // Each stream receives exactly one result. Cancellation ends only this subscriber's stream.
    var iterator = subscription.stream.makeAsyncIterator()
    guard let result = await iterator.next() else {
      let id = subscription.flightID
      flights[id]?.waiters.removeValue(forKey: subscription.waiterID)
      if flights[id]?.waiters.isEmpty == true {
        if activeFlights[key] == id { activeFlights.removeValue(forKey: key) }
        flights.removeValue(forKey: id)?.task.cancel()
      }
      publishFlightStatistics()
      throw CancellationError()
    }
    try Task.checkCancellation()
    let entry = try result.get()
    guard entries[key]?.id == entry.id else { throw WebClientMaterialError.superseded }
    return entry
  }

  private func finishFlight(id: UUID, result: Result<Contents, any Error>) {
    guard let flight = flights.removeValue(forKey: id) else { return }
    let current = activeFlights[flight.key] == id
    if current { activeFlights.removeValue(forKey: flight.key) }
    let outcome: Result<Entry, any Error>
    switch result {
    case .failure(let error):
      outcome = .failure(error)
    case .success(let contents) where current:
      let entry = Entry(id: id, fetchedAt: now(), contents: contents)
      entries[flight.key] = entry
      outcome = .success(entry)
    case .success:
      outcome = .failure(WebClientMaterialError.superseded)
    }
    for waiter in flight.waiters.values {
      waiter.yield(outcome)
      waiter.finish()
    }
    publishFlightStatistics()
  }

  private func cancelFlights(where matches: (Key) -> Bool) {
    // Detach the old flight immediately. Its callers still own their subscriptions until
    // the loader exits or they cancel, and cannot consume a replacement flight's result.
    for key in activeFlights.keys.filter(matches) {
      if let id = activeFlights.removeValue(forKey: key) { flights[id]?.task.cancel() }
    }
    publishFlightStatistics()
  }

  public func discard(_ account: AccountID) {
    entries = entries.filter { $0.key.owner.id != account }
    cancelFlights { $0.owner.id == account }
  }
}

/// The home page through the reviewed X-WEB-03 record in the account's own request context
/// (its Cookie, browser profile, ownership checks and Cookie rotation), and the main script from
/// the public CDN without any credential.
public struct LiveWebClientPages: WebClientPageLoading {
  static let scriptLimit = 8 * 1024 * 1024
  private let service: AccountService
  private let pipeline: RequestPipeline
  private let transport: any HTTPTransport
  #if DEBUG
    private let report: ProbeReporter?

    public init(
      service: AccountService, pipeline: RequestPipeline, transport: any HTTPTransport,
      report: ProbeReporter? = nil
    ) {
      self.service = service
      self.pipeline = pipeline
      self.transport = transport
      self.report = report
    }

    private func makeDocumentObserver() -> (@Sendable (NetworkResponse) -> Void)? {
      guard let report else { return nil }
      return { report(WebClientDocument.report($0)) }
    }
  #else
    public init(
      service: AccountService, pipeline: RequestPipeline, transport: any HTTPTransport
    ) {
      self.service = service
      self.pipeline = pipeline
      self.transport = transport
    }

    private func makeDocumentObserver() -> (@Sendable (NetworkResponse) -> Void)? { nil }
  #endif

  public func homePage(owner: AccountRef, profile: BrowserProfile) async throws -> String {
    guard
      let record = EndpointRegistry.bundled.reviewed.first(where: {
        $0.contractID == "X-WEB-03" && $0.response == .document
      }), let url = record.baseURL
    else { throw WebClientMaterialError.unavailable }
    let origins: Set<NetworkOrigin> = [try NetworkOrigin(url)]
    let endpoint = try PipelineEndpoint(
      key: record.key, sourceDigest: record.digest, baseURL: url, method: record.method,
      action: .read, idempotent: true, graphQL: false, requiredRoots: [],
      maximumBytes: 4 * 1024 * 1024,
      timeout: TimeoutProfile(name: "web-document", idleSeconds: 20, overall: .seconds(45)),
      headers: HeaderProfile.browser(profile, origins: origins, extras: record.headers),
      redirects: RedirectPolicy(maximumHops: 3, allowedOrigins: origins),
      retry: RetryPolicy(maximumAttempts: 2),
      challenge: .xWebDocument, response: .document)
    // Material belongs to the account, not to the page that asked for it first.
    let request = try await service.beginRequest(owner: owner, scope: .background)
    let observed = makeDocumentObserver()
    let finalURL = Mutex<URL?>(nil)
    let context = await service.pipelineContext(
      for: request, bearer: nil, requireCSRF: false,
      observeResponse: { response in
        finalURL.withLock { $0 = response.url }
        observed?(response)
      })
    do {
      let body = try await pipeline.execute(
        endpoint: endpoint, context: context,
        buildRequest: {
          var request = URLRequest(url: url)
          request.httpMethod = record.method
          return request
        }, decode: { $0.body }, commit: { _, _ in })
      await service.finishRequest(id: request.lease.requestID, account: request.lease.credential)
      if let landed = finalURL.withLock({ $0 }), Self.isLoginRedirect(landed) {
        throw WebClientMaterialError.sessionExpired
      }
      if let cookieUserID = await service.cookieUserID(for: owner, origin: url),
        cookieUserID != owner.id.userID
      {
        throw WebClientMaterialError.accountMismatch
      }
      return String(decoding: body, as: UTF8.self)
    } catch {
      await service.finishRequest(id: request.lease.requestID, account: request.lease.credential)
      if let landed = finalURL.withLock({ $0 }), Self.isLoginRedirect(landed) {
        throw WebClientMaterialError.sessionExpired
      }
      if case RequestFailure.envelope(let envelope) = error, envelope.transportStatus == 401 {
        throw WebClientMaterialError.sessionExpired
      }
      throw error
    }
  }

  private static func isLoginRedirect(_ url: URL) -> Bool {
    ["/login", "/i/flow/login"].contains(url.path.lowercased())
  }

  /// Cross-checks the active session via the reviewed `X-REST-01` account settings endpoint when
  /// the home document did not expose `session.user_id`. Returns the account's `screen_name` when
  /// verified, throws `.sessionExpired`/`.accountMismatch` on confirmed invalidation, and lets
  /// transient transport errors propagate without expiring the account.
  public func verifyAccountSession(
    owner: AccountRef, profile: BrowserProfile, bearer: String,
    transactions: (any TransactionStamping)? = nil
  ) async throws -> String? {
    guard
      let settingsProfile = try SettingsRequestProfile.reviewed(
        EndpointRegistry.bundled.reviewed(.xRest01Web1), browser: profile)
    else { return nil }
    let request = try await service.beginRequest(owner: owner, scope: .background)
    let transactionContext =
      settingsProfile.transactionIDs
      ? transactions.map { TransactionContext(stamping: $0, method: settingsProfile.read.method) }
      : nil
    let context = await service.pipelineContext(
      for: request, bearer: bearer, transactions: transactionContext, requireCSRF: true)
    let targetURL = settingsProfile.read.baseURL
    do {
      let screenName: String? = try await pipeline.execute(
        endpoint: settingsProfile.read, context: context,
        buildRequest: {
          var components = URLComponents(url: targetURL, resolvingAgainstBaseURL: false)
          if !settingsProfile.readQuery.isEmpty {
            components?.queryItems = settingsProfile.readQuery
          }
          var req = URLRequest(url: components?.url ?? targetURL)
          req.httpMethod = settingsProfile.read.method
          return req
        },
        decode: { envelope in
          envelope.data?.at(["screen_name"])?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        },
        commit: { _, _ in })
      await service.finishRequest(id: request.lease.requestID, account: request.lease.credential)
      if let cookieUserID = await service.cookieUserID(for: owner, origin: targetURL),
        cookieUserID != owner.id.userID
      {
        throw WebClientMaterialError.accountMismatch
      }
      return screenName?.isEmpty == false ? screenName : nil
    } catch {
      await service.finishRequest(id: request.lease.requestID, account: request.lease.credential)
      if let reason = SessionAuthClassification.reason(for: error) {
        switch reason {
        case .invalidCredentials, .expiredToken, .unconfirmedUnauthorized:
          throw WebClientMaterialError.sessionExpired
        case .missingCSRF, .csrfMismatch:
          break
        }
      }
      throw error
    }
  }

  public func script(_ url: URL, profile: BrowserProfile) async throws -> String {
    // Both client layouts serve their scripts here: `responsive-web` and the newer `x-web`.
    guard url.scheme == "https", url.host() == "abs.twimg.com", url.user() == nil,
      url.port == nil, url.query() == nil,
      ["/responsive-web/", "/x-web/"].contains(where: { url.path().hasPrefix($0) })
    else { throw WebClientMaterialError.missingScript }
    var request = URLRequest(url: url)
    request.httpMethod = "GET"
    request.httpShouldHandleCookies = false
    request.timeoutInterval = 30
    request.setValue(profile.userAgent, forHTTPHeaderField: "User-Agent")
    request.setValue(profile.acceptLanguage, forHTTPHeaderField: "Accept-Language")
    request.setValue("https://x.com/", forHTTPHeaderField: "Referer")
    let signpost = scriptSignposter.beginInterval("Script", id: scriptSignposter.makeSignpostID())
    let response: NetworkResponse
    do {
      response = try await transport.send(request, maximumBytes: Self.scriptLimit)
    } catch {
      scriptSignposter.endInterval(
        "Script", signpost, "\(Task.isCancelled ? "cancelled" : "failed", privacy: .public)")
      throw error
    }
    scriptSignposter.endInterval("Script", signpost, "\(response.timingSummary, privacy: .public)")
    guard response.status == 200 else {
      throw WebClientMaterialError.scriptFailed(status: response.status)
    }
    return String(decoding: response.body, as: UTF8.self)
  }
}
