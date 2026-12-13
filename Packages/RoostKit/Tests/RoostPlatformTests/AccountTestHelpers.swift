import CryptoKit
import Foundation
import ImageIO
import RoostContracts
import RoostCredentials
import RoostDiagnostics
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostPersistence
import RoostProtocol
import RoostTestSupport
import RoostText
import Synchronization
import Testing
import UniformTypeIdentifiers

@testable import RoostLive
@testable import RoostNetworking
@testable import RoostPlatform
@testable import RoostSynthetic

actor SaveGate {
  private var entered = false
  private var waiter: CheckedContinuation<Void, Never>?
  private var release: CheckedContinuation<Void, Never>?
  func wait() async {
    entered = true
    waiter?.resume()
    waiter = nil
    await withCheckedContinuation { release = $0 }
  }
  func waitForEntry() async {
    if entered { return }
    await withCheckedContinuation { waiter = $0 }
  }
  func open() {
    release?.resume()
    release = nil
  }
}

actor TestSecrets: SecretStore {
  private var records: [SecretKey: Data] = [:]
  private var failWrite = false
  private(set) var writes = 0
  private var gate: SaveGate?
  func read(_ key: SecretKey) -> Data? { records[key] }
  func failNextWrite() { failWrite = true }
  func pauseNextWrite(_ gate: SaveGate) { self.gate = gate }
  func replace(_ key: SecretKey, expected: Data?, value: Data?) async throws {
    if value != nil { writes += 1 }
    if value != nil, let gate {
      self.gate = nil
      await gate.wait()
    }
    guard records[key] == expected else { throw SecretStoreError.changed }
    if value != nil, failWrite {
      failWrite = false
      throw SecretStoreError.system(-50)
    }
    records[key] = value
  }
}

@MainActor final class TestWebContexts: WebContextStore {
  var contexts: Set<UUID> = []
  var failRemoval = false
  var removed: [UUID] = []
  func identifiers() -> [UUID] { Array(contexts) }
  func remove(_ contextID: UUID) throws {
    if failRemoval { throw AccountServiceError.notReady }
    contexts.remove(contextID)
    removed.append(contextID)
  }
}

/// A keychain that refuses every read while locked, as before the device's first unlock.
actor LockableSecrets: SecretStore {
  let base: TestSecrets
  var locked = true
  init(base: TestSecrets) { self.base = base }
  func unlock() { locked = false }
  func read(_ key: SecretKey) async throws -> Data? {
    if locked { throw SecretStoreError.system(-25308) }
    return await base.read(key)
  }
  func replace(_ key: SecretKey, expected: Data?, value: Data?) async throws {
    if locked { throw SecretStoreError.system(-25308) }
    try await base.replace(key, expected: expected, value: value)
  }
}

@MainActor struct Fixture {
  let store: PersistenceActor
  let secrets: TestSecrets
  let vault: CredentialVault
  let contexts: TestWebContexts
  let pointer: ActiveAccountPointer
  let service: AccountService

  static func make() async throws -> Fixture {
    let store = try await PersistenceActor.open(inMemory: true)
    let secrets = TestSecrets()
    let vault = CredentialVault(store: secrets)
    let contexts = TestWebContexts()
    let pointer = ActiveAccountPointer.inMemory()
    let service = AccountService(
      persistence: store, vault: vault, pointer: pointer, webContexts: contexts,
      ownsAllWebContexts: false)
    try await service.start()
    return Fixture(
      store: store, secrets: secrets, vault: vault, contexts: contexts,
      pointer: pointer, service: service)
  }

  func candidate(_ id: String) throws -> WebLoginCandidate {
    let profile = try BrowserProfile(
      userAgent: "SYNTHETIC-WebKit/1", acceptLanguage: "en", source: .runtime)
    return try WebIdentity.candidate(
      cookies: [
        CookieRecord(name: "auth_token", value: "SYNTHETIC", domain: ".x.com"),
        CookieRecord(name: "ct0", value: "SYNTHETIC-CSRF", domain: ".x.com"),
        CookieRecord(name: "twid", value: "u%3D" + id, domain: ".x.com"),
      ], profile: profile, at: #require(URL(string: "https://x.com/home")))
  }

  @discardableResult
  func signIn(_ id: String) async throws -> LoginLease {
    let lease = try await service.beginLogin()
    contexts.contexts.insert(lease.contextID)
    try await service.completeLogin(candidate(id), lease: lease)
    return lease
  }

  func restart(diagnostics: Diagnostics = Diagnostics(category: .persistence)) async throws
    -> AccountService
  {
    let service = AccountService(
      persistence: store, vault: vault, pointer: pointer, webContexts: contexts,
      ownsAllWebContexts: false, diagnostics: diagnostics)
    try await service.start()
    return service
  }
}

struct OpenGate: EndpointExecutionGate {
  func validate(_ endpoint: PipelineEndpoint) throws {}
}

actor WriteFailureTransport: HTTPTransport {
  private var responses: [NetworkResponse]
  private let failure: URLError
  private(set) var writeCount = 0
  init(_ responses: [NetworkResponse], failure: URLError) {
    self.responses = responses
    self.failure = failure
  }
  func send(_ request: URLRequest, maximumBytes: Int) throws -> NetworkResponse {
    if !responses.isEmpty { return responses.removeFirst() }
    writeCount += 1
    throw failure
  }
}

typealias ScriptedTransport = StubHTTPTransport

actor Attempts {
  private(set) var count = 0
  func next() -> Int {
    count += 1
    return count
  }
}

actor MaterialFetches {
  private var counts: [AccountID: Int] = [:]
  func next(_ account: AccountID) -> Int {
    counts[account, default: 0] += 1
    return counts[account] ?? 0
  }
}

struct SyntheticTransactions: TransactionIDGenerating {
  let fetches: MaterialFetches
  var prepare: (@Sendable (AccountRef) async throws -> Void)? = nil
  func material(for owner: AccountRef, profile: BrowserProfile) async throws -> String {
    try await prepare?(owner)
    return "m\(await fetches.next(owner.id))"
  }
  func transactionID(method: String, path: String, material: String) throws -> String {
    "SYNTHETIC-\(material)-\(method)"
  }
}

struct SyntheticCatalog: TimelineRequestCatalog {
  let profile: TimelineRequestProfile
  func profile(for query: QueryIdentity, browser: BrowserProfile) -> TimelineRequestProfile? {
    query.timeline == .home ? profile : nil
  }
}

actor InstantClock: RequestClock {
  private var elapsed: Duration = .zero
  func now() -> Duration { elapsed }
  func sleep(for duration: Duration) async throws { elapsed += duration }
}

/// Media IDs follow the INIT count; the named attachment stays "processing" forever.
actor ScriptedMedia: MediaUploadCommands {
  private(set) var initialized = 0
  private var stuck: Set<String>
  private var stuckCalls: Set<Int>
  private var media: [String: Int] = [:]
  init(stuck: Set<String> = [], stuckCalls: Set<Int> = []) {
    self.stuck = stuck
    self.stuckCalls = stuckCalls
  }
  func unstick() {
    stuck.removeAll()
    stuckCalls.removeAll()
  }
  func initialize(totalBytes: Int, mediaType: String, category: String, owner: AccountRef)
    -> String
  {
    initialized += 1
    let id = "media-\(initialized)"
    media[id] = totalBytes
    return id
  }
  func append(
    mediaID: String, segmentIndex: Int, segment: URL, owner: AccountRef,
    progress: (@Sendable (Int) -> Void)? = nil
  ) {}
  func finalize(mediaID: String, originalMD5: String, owner: AccountRef) -> ProcessingState {
    state(mediaID)
  }
  func status(mediaID: String, owner: AccountRef) -> ProcessingState { state(mediaID) }
  private func state(_ id: String) -> ProcessingState {
    let call = Int(id.replacingOccurrences(of: "media-", with: "")) ?? 0
    return stuck.contains(String(media[id] ?? 0)) || stuckCalls.contains(call)
      ? .inProgress(checkAfterSeconds: 60) : .succeeded
  }
}

actor ScriptedPublisher: PostCreating {
  nonisolated var capabilities: PostCreationCapabilities { [.standard] }
  private(set) var created: [[String]] = []
  var failNext = false
  func failing() { failNext = true }
  func create(
    _ request: PostCreation, owner: AccountRef,
    beforeSend: @escaping @Sendable () async throws -> Void,
    onDispatched: @escaping @Sendable () -> Void
  ) async throws -> PostIdentity {
    guard case .standard(_, _, let mediaIDs, _) = request else { throw PublishingError.unavailable }
    try await beforeSend()
    onDispatched()
    created.append(mediaIDs)
    if failNext {
      failNext = false
      throw URLError(.timedOut)
    }
    return PostIdentity(postID: "published-\(created.count)")
  }
}

/// The Cookie header and CSRF value the account's next request would carry, read through the
/// request path.
@MainActor func currentCookies(_ service: AccountService, owner: AccountRef) async throws
  -> CookieHeaderSnapshot
{
  let request = try await service.beginRequest(owner: owner, scope: .background)
  defer { Task { await service.finishRequest(request) } }
  let url = try #require(URL(string: "https://x.com/home"))
  let material = try await service.pipelineContext(for: request, bearer: nil)
    .authentication(url, request.lease.credential)
  guard case .cookie(let snapshot, _, _) = material.payload else {
    throw OwnershipError.superseded
  }
  return snapshot
}
