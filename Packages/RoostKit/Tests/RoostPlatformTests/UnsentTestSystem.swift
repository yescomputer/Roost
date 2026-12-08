import Foundation
import RoostContracts
import RoostCredentials
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostPersistence
import RoostPlatform
import RoostProtocol
import Synchronization
import Testing

@testable import RoostApplication
@testable import RoostLive
@testable import RoostNetworking

/// Synthetic boundary implementations only. Every test uses AccountService, the live sender,
/// RequestPipeline, normalizers, coordinator and the actual persistent journal.
enum UnsentFault: String, Sendable, CaseIterable {
  case none, materialOffline, materialEnvelope, headerOffline, headerInvalid
  case refusal, httpRefusal, partialACK, malformedError, malformedACK, rateLimited, accountLocked
  case timeout, connection, thrownCancellation, readFailure, wrongReadContent, wrongReadTime,
    missingReadRoot
}
actor UnsentTestTransport: HTTPTransport {
  var fault: UnsentFault
  var rows: [UnsentKind: [UnsentPost]]
  private(set) var writes = 0
  private(set) var reads = 0
  private(set) var requests: [URLRequest] = []
  var otherRows: [String: [UnsentKind: [UnsentPost]]] = [:]
  var nextID = "SYNTHETIC-created"
  var cleanupFault: UnsentFault = .none
  var publishedText: String?
  var detailWrong = false
  var afterWrite: @Sendable () async -> Void = {}
  var afterRead: @Sendable () async throws -> Void = {}
  var retainedDeleteIDs: Set<String> = []
  private var readFixtures: [String: JSONValue] = [:]
  func setReadFixture(_ operation: String, _ value: JSONValue) { readFixtures[operation] = value }
  private(set) var uploadSteps: [String] = []
  private(set) var appendedBytes = 0
  var afterUpload: @Sendable (String) async throws -> Void = { _ in }
  func setAfterUpload(_ action: @escaping @Sendable (String) async throws -> Void) {
    afterUpload = action
  }
  let ownerID: String
  init(fault: UnsentFault, rows: [UnsentKind: [UnsentPost]], ownerID: String) {
    self.fault = fault
    self.rows = rows
    self.ownerID = ownerID
  }
  func setAfterRead(_ action: @escaping @Sendable () async throws -> Void) { afterRead = action }
  func retainDeleted(_ ids: Set<String>) { retainedDeleteIDs = ids }
  func setCleanupFault(_ value: UnsentFault) { cleanupFault = value }
  func setDetailWrong(_ value: Bool) { detailWrong = value }
  func setAfterWrite(_ action: @escaping @Sendable () async -> Void) { afterWrite = action }
  func setFault(_ value: UnsentFault) { fault = value }
  func replace(_ kind: UnsentKind, _ values: [UnsentPost]) { rows[kind] = values }
  func replaceAccount(_ id: String, _ values: [UnsentKind: [UnsentPost]]) { otherRows[id] = values }
  func setID(_ id: String) { nextID = id }
  func counts() -> (writes: Int, reads: Int) { (writes, reads) }
  func send(_ request: URLRequest, maximumBytes: Int) async throws -> NetworkResponse {
    requests.append(request)
    let url = try #require(request.url)
    if url.path.hasSuffix("/cards/create.json") {
      return NetworkResponse(
        url: url, status: 200, headers: [:],
        body: Data(#"{"status":"OK","card_uri":"card://SYNTHETIC-poll"}"#.utf8))
    }
    if url.path.hasSuffix("/media/upload.json") {
      let command = try #require(
        URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
          .first { $0.name == "command" }?.value)
      uploadSteps.append(command)
      try await afterUpload(command)
      return NetworkResponse(
        url: url, status: 200, headers: [:],
        body: Data(#"{"media_id_string":"SYNTHETIC-photo-media"}"#.utf8))
    }
    let cookie = request.value(forHTTPHeaderField: "Cookie") ?? ""
    let requestOwner =
      cookie.components(separatedBy: ";").compactMap { item -> String? in
        let part = item.trimmingCharacters(in: .whitespaces)
        return part.hasPrefix("twid=u%3D") ? String(part.dropFirst("twid=u%3D".count)) : nil
      }.first ?? ownerID
    var requestRows = requestOwner == ownerID ? rows : otherRows[requestOwner, default: [:]]
    let op = url.lastPathComponent
    let isRead = request.httpMethod == "GET"
    let fault = op == "DeleteDraftTweet" && publishedText != nil ? cleanupFault : self.fault
    var response: JSONValue
    var status = 200
    if isRead {
      reads += 1
      try await afterRead()
      if writes > 0 && fault == .readFailure { throw URLError(.notConnectedToInternet) }
      if let fixture = readFixtures[op], op != "TweetDetail" || publishedText == nil {
        response = fixture
      } else if op == "TweetDetail", let text = publishedText {
        let tweet: JSONValue = .object([
          "__typename": .string("Tweet"), "rest_id": .string("SYNTHETIC-post"),
          "core": .object([
            "user_results": .object(["result": .object(["rest_id": .string(ownerID)])])
          ]),
          "legacy": .object([
            "id_str": .string("SYNTHETIC-post"), "user_id_str": .string(ownerID),
            "conversation_id_str": .string("SYNTHETIC-post"),
            "full_text": .string(detailWrong ? "SYNTHETIC wrong" : text),
            "is_quote_status": .bool(false),
          ]),
        ])
        response = .object([
          "data": .object([
            "threaded_conversation_with_injections_v2": .object([
              "instructions": .array([
                .object([
                  "entries": .array([
                    .object([
                      "content": .object([
                        "itemContent": .object(["tweet_results": .object(["result": tweet])])
                      ])
                    ])
                  ])
                ])
              ])
            ])
          ])
        ])
      } else if writes > 0 && fault == .missingReadRoot {
        response = .object(["data": .object([:])])
      } else {
        let kind: UnsentKind = op == "FetchDraftTweets" ? .draft : .scheduled
        var values = requestRows[kind] ?? []
        if writes > 0 && fault == .wrongReadContent {
          values = values.map { post in
            var content = post.content
            content.fields["status"] = .string("SYNTHETIC different")
            return UnsentPost(
              id: post.id, kind: post.kind, content: content,
              executeAtSeconds: post.executeAtSeconds, state: post.state, authorID: post.authorID)
          }
        }
        if writes > 0 && fault == .wrongReadTime {
          values = values.map {
            UnsentPost(
              id: $0.id, kind: $0.kind, content: $0.content,
              executeAtSeconds: ($0.executeAtSeconds ?? 0) + 1, state: $0.state,
              authorID: $0.authorID)
          }
        }
        let items = values.map { value -> JSONValue in
          var fields = value.content.fields
          fields["type"] = .string("PostTweetRequest")
          var row: [String: JSONValue] = [
            "rest_id": .string(value.id), "tweet_create_request": .object(fields),
          ]
          if kind == .draft {
            row["user_results"] = .object([
              "result": .object(["rest_id": .string(value.authorID ?? requestOwner)])
            ])
          } else {
            row["scheduling_info"] = .object([
              "execute_at": .integer((value.executeAtSeconds ?? 0) * 1000),
              "state": .string("Scheduled"),
            ])
          }
          return .object(row)
        }
        let viewer: JSONValue =
          kind == .draft
          ? .object(["draft_list": .object(["response_data": .array(items)])])
          : .object(["scheduled_tweet_list": .array(items)])
        response = .object(["data": .object(["viewer": viewer])])
      }
    } else {
      writes += 1
      let payload = try JSONValue.parse(try #require(request.httpBody))
      let variables = try #require(payload.at(["variables"])?.objectValue)
      let kind: UnsentKind = op.contains("Scheduled") ? .scheduled : .draft
      let root: String
      switch op {
      case "CreateTweet": root = "create_tweet"
      case "CreateDraftTweet", "CreateScheduledTweet": root = "tweet"
      case "EditDraftTweet": root = "drafttweet_put"
      case "EditScheduledTweet": root = "scheduledtweet_put"
      case "DeleteDraftTweets": root = "draft_tweets_batch_delete"
      case "DeleteDraftTweet": root = "drafttweet_delete"
      case "DeleteScheduledTweet": root = "scheduledtweet_delete"
      default: throw UnsentError.unavailable
      }
      let ack: JSONValue =
        op == "CreateTweet"
        ? .object([
          root: .object([
            "tweet_results": .object([
              "result": .object([
                "rest_id": .string("SYNTHETIC-post"),
                "card": .object(["legacy": .object(["url": variables["card_uri"] ?? .null])]),
              ])
            ])
          ])
        ])
        : op.hasPrefix("Create")
          ? .object([root: .object(["rest_id": .string(nextID)])])
          : .object([root: .string("Done")])
      if ![UnsentFault.refusal, .httpRefusal, .rateLimited, .accountLocked].contains(fault) {
        if op == "CreateTweet" {
          publishedText = variables["tweet_text"]?.stringValue
        } else if op.hasPrefix("Create") || op.hasPrefix("Edit") {
          let id =
            op.hasPrefix("Create")
            ? nextID
            : try #require(
              variables[kind == .draft ? "draft_tweet_id" : "scheduled_tweet_id"]?.stringValue)
          let value = UnsentPost(
            id: id, kind: kind,
            content: UnsentContent(
              fields: try #require(variables["post_tweet_request"]?.objectValue)),
            executeAtSeconds: variables["execute_at"]?.integerValue,
            state: kind == .scheduled ? .scheduled : nil,
            authorID: kind == .draft ? requestOwner : nil)
          requestRows[kind, default: []].removeAll { $0.id == id }
          requestRows[kind, default: []].append(value)
        } else {
          let ids: [String]
          if let batch = variables["draft_tweet_ids"]?.arrayValue {
            ids = batch.compactMap(\.stringValue)
          } else {
            ids = [
              try #require(
                variables[kind == .draft ? "draft_tweet_id" : "scheduled_tweet_id"]?.stringValue)
            ]
          }
          requestRows[kind, default: []].removeAll {
            ids.contains($0.id) && !retainedDeleteIDs.contains($0.id)
          }
        }
      }
      if requestOwner == ownerID {
        rows = requestRows
      } else {
        otherRows[requestOwner] = requestRows
      }
      await afterWrite()
      switch fault {
      case .timeout: throw URLError(.timedOut)
      case .connection: throw URLError(.networkConnectionLost)
      case .thrownCancellation: throw CancellationError()
      case .refusal, .httpRefusal, .rateLimited, .accountLocked:
        status = fault == .httpRefusal ? 403 : (fault == .rateLimited ? 429 : 200)
        response = .object([
          "errors": .array([
            .object([
              "code": .integer(fault == .rateLimited ? 88 : (fault == .accountLocked ? 326 : 186)),
              "message": .string("SYNTHETIC refusal"),
            ])
          ])
        ])
      case .partialACK:
        response = .object(["data": ack, "errors": .array([.object(["code": .integer(186)])])])
      case .malformedError:
        response = .object([
          "errors": .array([
            .object(["code": .integer(186)]), .object(["message": .string("SYNTHETIC incomplete")]),
          ])
        ])
      case .malformedACK: response = .object(["data": .object([root: .null])])
      default: response = .object(["data": ack])
      }
    }
    return NetworkResponse(
      url: url, status: status, headers: [:], body: try JSONEncoder().encode(response))
  }
  func upload(
    _ request: URLRequest, fromFile file: URL, maximumBytes: Int,
    progress: (@Sendable (Int64) -> Void)? = nil
  ) async throws
    -> NetworkResponse
  {
    appendedBytes += try Data(contentsOf: file).count
    return try await send(request, maximumBytes: maximumBytes)
  }
}
fileprivate actor UnsentTestSecrets: SecretStore {
  var values: [SecretKey: Data] = [:]
  func read(_ key: SecretKey) -> Data? { values[key] }
  func replace(_ key: SecretKey, expected: Data?, value: Data?) throws {
    guard values[key] == expected else { throw SecretStoreError.changed }
    values[key] = value
  }
}
@MainActor final class UnsentTestContexts: WebContextStore {
  var values: Set<UUID> = []
  func identifiers() -> [UUID] { Array(values) }
  func remove(_ contextID: UUID) { values.remove(contextID) }
}
struct UnsentTestGate: EndpointExecutionGate {
  func validate(_ endpoint: PipelineEndpoint) throws {}
}
final class UnsentTestMaterial: WebClientMaterialProviding, Sendable {
  let fault: UnsentFault
  private let calls = Mutex(0)
  init(_ fault: UnsentFault) { self.fault = fault }
  func material(for owner: AccountRef, profile: BrowserProfile) async throws -> WebClientMaterial {
    let call = calls.withLock {
      $0 += 1
      return $0
    }
    if call == 1 && fault == .materialOffline { throw URLError(.notConnectedToInternet) }
    if call == 1 && fault == .materialEnvelope {
      throw RequestFailure.envelope(
        ErrorEnvelope(
          transportStatus: 403, transportFailure: nil,
          serviceErrors: [ServiceError(code: 186)], decodeIssues: [], authMode: .cookie,
          credentialRevision: 1, partialData: false))
    }
    return WebClientMaterial(
      bearer: "SYNTHETIC", sessionUserID: owner.id.userID,
      scriptURL: URL(string: "https://abs.twimg.com/SYNTHETIC.js")!)
  }
  func discard(_ account: AccountID) async {}
}
final class UnsentTestTransactions: TransactionIDGenerating, Sendable {
  let fault: UnsentFault
  private let calls = Mutex(0)
  init(_ fault: UnsentFault) { self.fault = fault }
  func material(for owner: AccountRef, profile: BrowserProfile) -> String { "SYNTHETIC" }
  func transactionID(method: String, path: String, material: String) throws -> String {
    let call = calls.withLock {
      $0 += 1
      return $0
    }
    if call == 1 && fault == .headerOffline { throw URLError(.notConnectedToInternet) }
    if call == 1 && fault == .headerInvalid { return "" }
    return "SYNTHETIC-TRANSACTION"
  }
}
final class UnsentTrackingService: UnsentPostServing, Sendable {
  let base: any UnsentPostServing
  let callbacks = Mutex(0)
  let afterACK: @Sendable () async -> Void
  init(base: any UnsentPostServing, afterACK: @escaping @Sendable () async -> Void = {}) {
    self.base = base
    self.afterACK = afterACK
  }
  func list(_ kind: UnsentKind, owner: AccountRef) async throws -> [UnsentPost] {
    try await base.list(kind, owner: owner)
  }
  func write(
    _ operation: UnsentOperation, content: UnsentContent, expected: [UnsentPost], owner: AccountRef,
    beforeSend: @escaping @Sendable () async throws -> Void,
    onDispatched: @escaping @Sendable () -> Void
  ) async throws -> String? {
    let value = try await base.write(
      operation, content: content, expected: expected, owner: owner, beforeSend: beforeSend,
      onDispatched: {
        self.callbacks.withLock { $0 += 1 }
        onDispatched()
      })
    await afterACK()
    return value
  }
}

/// Observes the real LivePostPublisher callback without deciding or replacing its outcome.
final class UnsentObservedPosts: PostCreating, Sendable {
  let base: any PostCreating
  let callbacks = Mutex(0)
  init(_ base: any PostCreating) { self.base = base }
  var capabilities: PostCreationCapabilities { base.capabilities }
  func validate(_ validation: PostCreationValidation, owner: AccountRef) async throws {
    try await base.validate(validation, owner: owner)
  }
  func create(
    _ request: PostCreation, owner: AccountRef,
    beforeSend: @escaping @Sendable () async throws -> Void,
    onDispatched: @escaping @Sendable () -> Void
  ) async throws -> PostIdentity {
    try await base.create(
      request, owner: owner, beforeSend: beforeSend,
      onDispatched: {
        self.callbacks.withLock { $0 += 1 }
        onDispatched()
      })
  }
  func readCommunity(_ id: String, owner: AccountRef) async throws -> CommunityPostingContext {
    try await base.readCommunity(id, owner: owner)
  }
}

@MainActor struct UnsentTestSystem {
  nonisolated static let now = Date(timeIntervalSince1970: 1_800_000_000)
  nonisolated static let seconds: Int64 = 1_800_604_800
  fileprivate let secrets: UnsentTestSecrets
  let owner: AccountRef
  let accounts: AccountService
  let contexts: UnsentTestContexts
  let database: PersistenceActor
  let drafts: DraftStore
  let journal: UnsentPublicationStore
  let transport: UnsentTestTransport
  let context: LiveRequestContext
  let live: LiveUnsentPosts
  let root: URL
  let pointer: ActiveAccountPointer
  let disk: Bool
  static func make(
    _ fault: UnsentFault = .none, rows: [UnsentKind: [UnsentPost]] = [:], disk: Bool = false
  )
    async throws -> Self
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let database = try await PersistenceActor.open(
      url: disk ? root.appendingPathComponent("database.store") : nil, inMemory: !disk)
    let secrets = UnsentTestSecrets()
    let pointer =
      disk
      ? ActiveAccountPointer.file(at: root.appendingPathComponent("active-account-v1.json"))
      : ActiveAccountPointer.inMemory()
    let contexts = UnsentTestContexts()
    let accounts = AccountService(
      persistence: database, vault: CredentialVault(store: secrets),
      pointer: pointer, webContexts: contexts,
      ownsAllWebContexts: false)
    try await accounts.start()
    let lease = try await accounts.beginLogin(target: nil)
    contexts.values.insert(lease.contextID)
    let candidate = try WebIdentity.candidate(
      cookies: [
        CookieRecord(name: "auth_token", value: "SYNTHETIC", domain: ".x.com"),
        CookieRecord(name: "ct0", value: "SYNTHETIC-CSRF", domain: ".x.com"),
        CookieRecord(name: "twid", value: "u%3D100001", domain: ".x.com"),
      ],
      profile: BrowserProfile(
        userAgent: "SYNTHETIC-WebKit/1", acceptLanguage: "en", source: .runtime),
      at: #require(URL(string: "https://x.com/home")))
    try await accounts.completeLogin(candidate, lease: lease)
    let owner = try #require(
      accounts.current?.accounts.first { $0.id == AccountID(userID: "100001") }?.reference)
    let transport = UnsentTestTransport(fault: fault, rows: rows, ownerID: owner.id.userID)
    let clock = MonotonicRequestClock()
    let pipeline = RequestPipeline(
      transport: transport,
      scheduler: try RequestScheduler(maximumRequests: 100, maximumPerOrigin: 20, clock: clock),
      clock: clock, gate: UnsentTestGate(), random: { 0.5 })
    let context = LiveRequestContext(
      service: accounts, pipeline: pipeline, webClient: UnsentTestMaterial(fault),
      transactions: BrowserMaterialCache(generator: UnsentTestTransactions(fault)))
    return Self(
      secrets: secrets, owner: owner, accounts: accounts, contexts: contexts, database: database,
      drafts: DraftStore(persistence: database),
      journal: UnsentPublicationStore(persistence: database),
      transport: transport, context: context,
      live: LiveUnsentPosts(context: context, now: { Self.now }),
      root: root,
      pointer: pointer, disk: disk)
  }
  /// Reopens committed SQLite storage and assembles fresh account, live sender and journal
  /// objects. Only the synthetic transport and credential-store boundary survive the restart.
  func coldRestart() async throws -> Self {
    let database = try await PersistenceActor.open(
      url: root.appendingPathComponent("database.store"))
    let contexts = UnsentTestContexts()
    contexts.values = self.contexts.values
    let reopenedPointer =
      disk
      ? ActiveAccountPointer.file(at: root.appendingPathComponent("active-account-v1.json"))
      : pointer
    let accounts = AccountService(
      persistence: database, vault: CredentialVault(store: secrets),
      pointer: reopenedPointer, webContexts: contexts,
      ownsAllWebContexts: false)
    try await accounts.start()
    let owner = try #require(accounts.current?.accounts.first { $0.id == self.owner.id }?.reference)
    let clock = MonotonicRequestClock()
    let pipeline = RequestPipeline(
      transport: transport,
      scheduler: try RequestScheduler(maximumRequests: 100, maximumPerOrigin: 20, clock: clock),
      clock: clock, gate: UnsentTestGate(), random: { 0.5 })
    let context = LiveRequestContext(
      service: accounts, pipeline: pipeline,
      webClient: UnsentTestMaterial(.none),
      transactions: BrowserMaterialCache(generator: UnsentTestTransactions(.none)))
    return Self(
      secrets: secrets, owner: owner, accounts: accounts, contexts: contexts,
      database: database, drafts: DraftStore(persistence: database),
      journal: UnsentPublicationStore(persistence: database), transport: transport,
      context: context,
      live: LiveUnsentPosts(context: context, now: { Self.now }), root: root,
      pointer: reopenedPointer, disk: disk)
  }
  func loginAgain(userID: String = "100001") async throws -> AccountRef {
    let accountID = AccountID(userID: userID)
    let lease = try await accounts.beginLogin(target: userID == owner.id.userID ? owner.id : nil)
    contexts.values.insert(lease.contextID)
    let candidate = try WebIdentity.candidate(
      cookies: [
        CookieRecord(name: "auth_token", value: "SYNTHETIC-RELOGIN", domain: ".x.com"),
        CookieRecord(name: "ct0", value: "SYNTHETIC-CSRF-RELOGIN", domain: ".x.com"),
        CookieRecord(name: "twid", value: "u%3D\(userID)", domain: ".x.com"),
      ],
      profile: BrowserProfile(
        userAgent: "SYNTHETIC-WebKit/1", acceptLanguage: "en", source: .runtime),
      at: #require(URL(string: "https://x.com/home")))
    try await accounts.completeLogin(candidate, lease: lease)
    return try #require(accounts.current?.accounts.first { $0.id == accountID }?.reference)
  }
  func coordinator(
    service: (any UnsentPostServing)? = nil, journal: (any UnsentPublicationPersisting)? = nil
  ) -> UnsentCoordinator {
    UnsentCoordinator(
      service: service ?? live, drafts: drafts, journal: journal ?? self.journal, now: { Self.now })
  }
  func draft(_ text: String = "SYNTHETIC new body") async throws -> Draft {
    try await drafts.save(Draft(owner: owner.id, target: .newPost, text: text), owner: owner)
  }
  func publisher(uploads: Bool = false, posts: (any PostCreating)? = nil) throws
    -> PublishCoordinator
  {
    PublishCoordinator(
      drafts: drafts, attachments: AttachmentStore(root: root),
      uploader: MediaUploader(
        commands: uploads
          ? LiveMediaUploadCommands(context: context, catalog: ReviewedMediaUploadCatalog())
          : UnsentNoUploads(),
        policy: try ProcessingWaitPolicy(), scratch: root),
      publisher: posts
        ?? LivePostPublisher(context: context, catalog: ReviewedPublishingCatalog()),
      category: { _, _ in "tweet_image" })
  }
  func sourceCoordinator(
    journal: (any UnsentPublicationPersisting)? = nil, posts: (any PostCreating)? = nil
  ) throws
    -> UnsentCoordinator
  {
    UnsentCoordinator(
      service: live, drafts: drafts, journal: journal ?? self.journal,
      attachments: AttachmentStore(root: root),
      publisher: try publisher(posts: posts), verifier: LiveThreadPostVerifier(context: context),
      now: { Self.now })
  }
  func close() {
    try? FileManager.default.removeItem(at: root)
  }
}

private struct UnsentNoUploads: MediaUploadCommands {
  func initialize(totalBytes: Int, mediaType: String, category: String, owner: AccountRef)
    async throws -> String
  { throw UnsentError.unavailable }
  func append(
    mediaID: String, segmentIndex: Int, segment: URL, owner: AccountRef,
    progress: (@Sendable (Int) -> Void)? = nil
  ) async throws {
    throw UnsentError.unavailable
  }
  func finalize(mediaID: String, originalMD5: String, owner: AccountRef) async throws
    -> ProcessingState
  { throw UnsentError.unavailable }
  func status(mediaID: String, owner: AccountRef) async throws -> ProcessingState {
    throw UnsentError.unavailable
  }
}
