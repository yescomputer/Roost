import Foundation
import RoostContracts
import RoostCredentials
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostPersistence
import RoostProtocol
import Synchronization
import Testing

@testable import RoostLive
@testable import RoostNetworking
@testable import RoostPlatform

private actor PublishScopeSecrets: SecretStore {
  private var records: [SecretKey: Data] = [:]
  func read(_ key: SecretKey) -> Data? { records[key] }
  func replace(_ key: SecretKey, expected: Data?, value: Data?) throws {
    guard records[key] == expected else { throw SecretStoreError.changed }
    records[key] = value
  }
}

@MainActor private final class PublishScopeWebContexts: WebContextStore {
  var contexts: Set<UUID> = []
  func identifiers() -> [UUID] { Array(contexts) }
  func remove(_ contextID: UUID) { contexts.remove(contextID) }
}

@MainActor private struct PublishScopeFixture {
  let service: AccountService
  let contexts: PublishScopeWebContexts
  let owner: AccountRef
  let other: AccountID

  static func make() async throws -> PublishScopeFixture {
    let contexts = PublishScopeWebContexts()
    let service = AccountService(
      persistence: try await PersistenceActor.open(inMemory: true),
      vault: CredentialVault(store: PublishScopeSecrets()),
      pointer: ActiveAccountPointer.inMemory(), webContexts: contexts,
      ownsAllWebContexts: false)
    try await service.start()
    try await signIn("100001", service: service, contexts: contexts)
    try await signIn("100002", service: service, contexts: contexts)
    let first = AccountID(userID: "100001")
    try await service.select(first)
    return PublishScopeFixture(
      service: service, contexts: contexts,
      owner: try #require(service.current?.accounts.first { $0.id == first }?.reference),
      other: AccountID(userID: "100002"))
  }

  static func signIn(
    _ userID: String, service: AccountService, contexts: PublishScopeWebContexts,
    target: AccountID? = nil
  ) async throws {
    let lease = try await service.beginLogin(target: target)
    contexts.contexts.insert(lease.contextID)
    let candidate = try WebIdentity.candidate(
      cookies: [
        CookieRecord(name: "auth_token", value: "SYNTHETIC", domain: ".x.com"),
        CookieRecord(name: "ct0", value: "SYNTHETIC-CSRF", domain: ".x.com"),
        CookieRecord(name: "twid", value: "u%3D" + userID, domain: ".x.com"),
      ],
      profile: BrowserProfile(
        userAgent: "SYNTHETIC-WebKit/1", acceptLanguage: "en", source: .runtime),
      at: #require(URL(string: "https://x.com/home")))
    try await service.completeLogin(candidate, lease: lease)
  }

  func replaceOwnerSession() async throws {
    try await Self.signIn(
      owner.id.userID, service: service, contexts: contexts, target: owner.id)
  }
}

private struct PublishScopeGate: EndpointExecutionGate {
  func validate(_ endpoint: PipelineEndpoint) throws {}
}

/// Mutates ownership at a deterministic checkpoint, after the request reached transport.
private actor PublishScopeTransport: HTTPTransport {
  let status: Int
  let body: Data
  let headers: [String: String]
  let beforeResponse: @Sendable () async throws -> Void
  private(set) var sent: [URLRequest] = []

  init(
    status: Int = 200, body: Data, headers: [String: String] = [:],
    beforeResponse: @escaping @Sendable () async throws -> Void = {}
  ) {
    self.status = status
    self.body = body
    self.headers = headers
    self.beforeResponse = beforeResponse
  }

  func send(_ request: URLRequest, maximumBytes: Int) async throws -> NetworkResponse {
    sent.append(request)
    try await beforeResponse()
    return NetworkResponse(
      url: try #require(request.url), status: status, headers: headers, body: body)
  }

  func upload(
    _ request: URLRequest, fromFile file: URL, maximumBytes: Int,
    progress: (@Sendable (Int64) -> Void)? = nil
  ) async throws
    -> NetworkResponse
  {
    #expect(FileManager.default.fileExists(atPath: file.path))
    return try await send(request, maximumBytes: maximumBytes)
  }
}

private struct PublishScopeMaterial: WebClientMaterialProviding {
  var beforeMaterial: @Sendable () async throws -> Void = {}
  func material(for owner: AccountRef, profile: BrowserProfile) async throws -> WebClientMaterial {
    try await beforeMaterial()
    return WebClientMaterial(
      bearer: "SYNTHETIC-WEB", sessionUserID: owner.id.userID,
      scriptURL: URL(string: "https://abs.twimg.com/responsive-web/client-web/main.0a.js")!)
  }
  func discard(_ account: AccountID) async {}
}

private struct PublishScopeTransactions: TransactionIDGenerating {
  func material(for owner: AccountRef, profile: BrowserProfile) -> String { "SYNTHETIC" }
  func transactionID(method: String, path: String, material: String) -> String {
    "SYNTHETIC-TRANSACTION"
  }
}

private enum PublishScopeOperation: Sendable {
  case initialize, append, finalize, status, videoInitialize, videoAppend, videoFinalize
  case metadata, create, delete, pollCard, pollPost, mixedCreate

  static let background: [Self] = [
    .initialize, .append, .finalize, .status,
    .videoInitialize, .videoAppend, .videoFinalize, .metadata, .create, .pollCard, .pollPost,
    .mixedCreate,
  ]

  /// APPEND answers 204 without a body, as observed on 2026-09-29.
  var status: Int { self == .append || self == .videoAppend ? 204 : 200 }

  var response: Data {
    switch self {
    case .initialize, .finalize, .videoInitialize:
      Data(#"{"media_id_string":"synthetic-media"}"#.utf8)
    case .status, .videoFinalize:
      Data(#"{"media_id_string":"synthetic-media","processing_info":{"state":"succeeded"}}"#.utf8)
    case .append, .videoAppend, .metadata: Data()
    case .create, .mixedCreate:
      Data(
        #"{"data":{"create_tweet":{"tweet_results":{"result":{"rest_id":"synthetic-post"}}}}}"#
          .utf8)
    case .pollPost:
      Data(
        #"{"data":{"create_tweet":{"tweet_results":{"result":{"rest_id":"synthetic-post","card":{"legacy":{"url":"card://synthetic-card"}}}}}}}"#
          .utf8)
    case .delete: Data(#"{"data":{"delete_tweet":{}}}"#.utf8)
    case .pollCard: Data(#"{"status":"OK","card_uri":"card://synthetic-card"}"#.utf8)
    }
  }

  @MainActor func run(
    _ fixture: PublishScopeFixture, transport: PublishScopeTransport,
    material: PublishScopeMaterial = PublishScopeMaterial()
  ) async throws {
    let clock = MonotonicRequestClock()
    let pipeline = RequestPipeline(
      transport: transport,
      scheduler: try RequestScheduler(maximumRequests: 100, maximumPerOrigin: 20, clock: clock),
      clock: clock, gate: PublishScopeGate(),
      random: { 0.5 })
    let transactions = BrowserMaterialCache(generator: PublishScopeTransactions())
    switch self {
    case .videoInitialize, .videoAppend, .videoFinalize:
      let commands = LiveMediaUploadCommands(
        context: LiveRequestContext(
          service: fixture.service, pipeline: pipeline, challenges: ChallengeCoordinator(),
          webClient: material),
        catalog: ReviewedVideoUploadCatalog()
      )
      let source = MediaUploadSource(
        totalBytes: 3, mediaType: "video/mp4", category: "amplify_video",
        segmentBytes: 3, originalMD5: "5289df737df57326fcdd22597afb1fac", durationMilliseconds: 3000
      )
      if self == .videoInitialize {
        #expect(
          try await commands.initialize(source: source, owner: fixture.owner) == "synthetic-media")
      } else if self == .videoFinalize {
        #expect(
          try await commands.finalize(
            mediaID: "synthetic-media", originalMD5: source.originalMD5,
            owner: fixture.owner) == .succeeded)
      } else {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try Data([1, 2, 3]).write(to: file)
        try await commands.append(
          mediaID: "synthetic-media", segmentIndex: 0, segment: file,
          source: source, owner: fixture.owner)
      }
    case .initialize, .append, .finalize, .status:
      let catalog: any MediaUploadRequestCatalog =
        self == .status ? ReviewedGIFUploadCatalog() : ReviewedMediaUploadCatalog()
      let commands = LiveMediaUploadCommands(
        context: LiveRequestContext(
          service: fixture.service, pipeline: pipeline, challenges: ChallengeCoordinator(),
          webClient: material),
        catalog: catalog
      )
      switch self {
      case .initialize:
        #expect(
          try await commands.initialize(
            totalBytes: 3, mediaType: "image/png", category: "tweet_image", owner: fixture.owner)
            == "synthetic-media")
      case .append:
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(
          UUID().uuidString + ".part")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data([1, 2, 3]).write(to: file)
        try await commands.append(
          mediaID: "synthetic-media", segmentIndex: 0, segment: file, owner: fixture.owner)
      case .finalize:
        #expect(
          try await commands.finalize(
            mediaID: "synthetic-media", originalMD5: "0f1e", owner: fixture.owner) == .succeeded)
      case .status:
        #expect(
          try await commands.status(mediaID: "synthetic-media", owner: fixture.owner) == .succeeded)
      default: Issue.record("Unexpected upload operation")
      }
    case .pollCard:
      let card = try await LivePollCardCreator(
        context: LiveRequestContext(
          service: fixture.service, pipeline: pipeline, webClient: material)
      ).createCard(
        PollCardInput(labels: ["Outside", "Inside"], durationMinutes: 5), owner: fixture.owner)
      #expect(card.cardURI == "card://synthetic-card")
    case .pollPost:
      let card = CreatedPollCard(
        creation: try PollCardCreation.decode(
          .object([
            "status": .string("OK"), "card_uri": .string("card://synthetic-card"),
          ]), httpStatus: 200),
        input: PollCardInput(labels: ["Outside", "Inside"], durationMinutes: 5),
        owner: fixture.owner)
      let publisher = LivePostPublisher(
        context: LiveRequestContext(
          service: fixture.service, pipeline: pipeline, challenges: ChallengeCoordinator(),
          webClient: material, transactions: transactions),
        catalog: ReviewedPublishingCatalog()
      )
      try await publisher.validatePollPublishing(owner: fixture.owner)
      #expect(
        try await publisher.createPoll(
          text: "A synthetic question?", card: card, owner: fixture.owner)
          == PostIdentity(postID: "synthetic-post"))
    case .mixedCreate:
      let publisher = LivePostPublisher(
        context: LiveRequestContext(
          service: fixture.service, pipeline: pipeline, challenges: ChallengeCoordinator(),
          webClient: material, transactions: transactions),
        catalog: ReviewedPublishingCatalog()
      )
      let media = [
        PostMediaEvidence(id: "synthetic-video", kind: .video),
        PostMediaEvidence(id: "synthetic-photo", kind: .photo, altText: "Blue"),
      ]
      #expect(
        try await publisher.createPhotoVideo(
          text: "Synthetic mixed.", media: media,
          owner: fixture.owner) == PostIdentity(postID: "synthetic-post"))
    case .metadata:
      try await LivePhotoMetadata(
        context: LiveRequestContext(
          service: fixture.service, pipeline: pipeline, challenges: ChallengeCoordinator(),
          webClient: material, transactions: transactions),
        catalog: ReviewedPhotoMetadataCatalog()
      ).setAltText("A synthetic bridge.", mediaID: "synthetic-media", owner: fixture.owner)
    case .create, .delete:
      let publisher = LivePostPublisher(
        context: LiveRequestContext(
          service: fixture.service, pipeline: pipeline, challenges: ChallengeCoordinator(),
          webClient: material, transactions: transactions),
        catalog: ReviewedPublishingCatalog()
      )
      if self == .create {
        #expect(
          try await publisher.create(
            text: "Synthetic post.", target: .newPost, mediaIDs: [], owner: fixture.owner)
            == PostIdentity(postID: "synthetic-post"))
      } else {
        try await publisher.delete(PostIdentity(postID: "synthetic-post"), owner: fixture.owner)
      }
    }
  }
}

private enum PublishScopeInvalidation: Sendable { case removal, replacement, credentialRotation }
private enum PublishScopePreparationChange: Sendable { case selection, replacement }

private nonisolated final class RequestContextResponses: Sendable {
  private let contracts = Mutex<[String]>([])
  func record(_ contract: String) { contracts.withLock { $0.append(contract) } }
  var recorded: [String] { contracts.withLock { $0 } }
}

@MainActor struct PublishRequestScopeTests {
  /// One assembly can share request dependencies without sharing a captured account or
  /// silently restoring material that a protocol-specific context deliberately omits.
  @Test func sharedContextPreservesMaterialRequirementsAndCapturesEachRequestOwner() async throws {
    let f = try await PublishScopeFixture.make()
    let transport = PublishScopeTransport(
      body: Data(
        #"{"media_id_string":"synthetic-media","data":{"create_tweet":{"tweet_results":{"result":{"rest_id":"synthetic-post"}}}}}"#
          .utf8))
    let clock = MonotonicRequestClock()
    let pipeline = RequestPipeline(
      transport: transport,
      scheduler: try RequestScheduler(maximumRequests: 100, maximumPerOrigin: 20, clock: clock),
      clock: clock, gate: PublishScopeGate(),
      random: { 0.5 })
    let material = PublishScopeMaterial()
    let observed = RequestContextResponses()
    let context = LiveRequestContext(
      service: f.service, pipeline: pipeline, webClient: material,
      transactions: BrowserMaterialCache(generator: PublishScopeTransactions()),
      responses: { contract, _ in observed.record(contract) })
    let plain = context.usingMaterial(webClient: material, transactions: nil)
    let uploads = LiveMediaUploadCommands(context: plain, catalog: ReviewedMediaUploadCatalog())
    let publisher = LivePostPublisher(context: context, catalog: ReviewedPublishingCatalog())
    #expect(
      try await uploads.initialize(
        totalBytes: 3, mediaType: "image/png", category: "tweet_image", owner: f.owner)
        == "synthetic-media")
    #expect(
      try await publisher.create(
        text: "Synthetic first.", target: .newPost, mediaIDs: [], owner: f.owner)
        == PostIdentity(postID: "synthetic-post"))

    try await f.service.select(f.other)
    let other = try #require(f.service.current?.accounts.first { $0.id == f.other }?.reference)
    #expect(
      try await publisher.create(
        text: "Synthetic second.", target: .newPost, mediaIDs: [], owner: other)
        == PostIdentity(postID: "synthetic-post"))
    let sent = await transport.sent
    try #require(sent.count == 3)
    #expect(sent[0].value(forHTTPHeaderField: "x-client-transaction-id") == nil)
    #expect(sent[1].value(forHTTPHeaderField: "x-client-transaction-id") == "SYNTHETIC-TRANSACTION")
    #expect(sent[2].value(forHTTPHeaderField: "x-client-transaction-id") == "SYNTHETIC-TRANSACTION")
    #expect(sent[0].value(forHTTPHeaderField: "Cookie")?.contains("twid=u%3D100001") == true)
    #expect(sent[1].value(forHTTPHeaderField: "Cookie")?.contains("twid=u%3D100001") == true)
    #expect(sent[2].value(forHTTPHeaderField: "Cookie")?.contains("twid=u%3D100002") == true)
    #expect(observed.recorded == ["X-MEDIA-01", "XGQL-317", "XGQL-317"])

    let unstamped = LivePostPublisher(context: plain, catalog: ReviewedPublishingCatalog())
    await #expect(throws: PublishingError.unavailable) {
      try await unstamped.create(
        text: "Synthetic refused.", target: .newPost, mediaIDs: [], owner: other)
    }
    let noWeb = LivePostPublisher(
      context: context.usingMaterial(webClient: nil, transactions: nil),
      catalog: ReviewedPublishingCatalog())
    await #expect(throws: PublishingError.unavailable) {
      try await noWeb.create(
        text: "Synthetic refused.", target: .newPost, mediaIDs: [], owner: other)
    }
    #expect(await transport.sent.count == 3)
    #expect(observed.recorded.count == 3)
  }

  /// A request already in flight is independent of account selection; its own Cookie rotation
  /// can still commit only to the original account. These responses never touch real X.
  @Test(arguments: PublishScopeOperation.background, [false, true])
  fileprivate func inFlightPublishStepsSurviveSelection(
    operation: PublishScopeOperation, rotateOwnCookie: Bool
  ) async throws {
    let f = try await PublishScopeFixture.make()
    let otherBefore = await f.service.registry.credential(for: f.other)
    let transport = PublishScopeTransport(
      status: operation.status, body: operation.response,
      headers: rotateOwnCookie
        ? ["set-cookie": "ct0=SYNTHETIC-ROTATED; Domain=.x.com; Path=/; Secure"] : [:],
      beforeResponse: { try await f.service.select(f.other) })
    try await operation.run(f, transport: transport)
    let requests = await transport.sent
    #expect(requests.count == 1)
    #expect(
      requests.first?.value(forHTTPHeaderField: "Cookie")?.contains("twid=u%3D100001") == true)
    #expect(f.service.current?.activeAccount == f.other)
    #expect(await f.service.registry.credential(for: f.other) == otherBefore)
    #expect(await f.service.registry.credential(for: f.owner.id)?.revision == 1)
    if rotateOwnCookie {
      #expect(try await currentCookies(f.service, owner: f.owner).csrf == "SYNTHETIC-ROTATED")
    }
  }

  @Test func deletionRemainsPageScopedAndCannotCommitAfterSelection() async throws {
    let f = try await PublishScopeFixture.make()
    let transport = PublishScopeTransport(body: PublishScopeOperation.delete.response) {
      try await f.service.select(f.other)
    }
    let failure = await #expect(
      throws: RequestFailure.self, "A page-scoped deletion must lose ownership after selection"
    ) {
      try await PublishScopeOperation.delete.run(f, transport: transport)
    }
    guard case .superseded = failure else {
      Issue.record("Expected a superseded request")
      return
    }
    #expect(await transport.sent.count == 1)
  }

  /// Background scope must not silently use a newer session acquired while preparing headers.
  /// A routine selection keeps the owner's session, so the step still sends as that account.
  @Test(
    arguments: PublishScopeOperation.background,
    [
      PublishScopePreparationChange.selection, .replacement,
    ])
  fileprivate func ownerChangeDuringPreparationNeverSendsAsAnotherSession(
    operation: PublishScopeOperation, change: PublishScopePreparationChange
  ) async throws {
    let f = try await PublishScopeFixture.make()
    let transport = PublishScopeTransport(status: operation.status, body: operation.response)
    let material = PublishScopeMaterial {
      switch change {
      case .selection: try await f.service.select(f.other)
      case .replacement: try await f.replaceOwnerSession()
      }
    }
    switch change {
    case .selection:
      try await operation.run(f, transport: transport, material: material)
      let requests = await transport.sent
      #expect(requests.count == 1)
      #expect(
        requests.first?.value(forHTTPHeaderField: "Cookie")?.contains("twid=u%3D100001") == true)
    case .replacement:
      await #expect(throws: OwnershipError.self) {
        try await operation.run(f, transport: transport, material: material)
      }
      #expect(await transport.sent.isEmpty)
    }
  }

  /// Selection and another request's Cookie rotation keep the session. Removal and replacement
  /// login still prevent an old response from being confirmed or retried.
  @Test(
    arguments: PublishScopeOperation.background,
    [
      PublishScopeInvalidation.removal, .replacement, .credentialRotation,
    ])
  fileprivate func invalidatedInFlightPublishStepsCannotCommitButRotationKeepsThem(
    operation: PublishScopeOperation, invalidation: PublishScopeInvalidation
  ) async throws {
    let f = try await PublishScopeFixture.make()
    let transport = PublishScopeTransport(status: operation.status, body: operation.response) {
      switch invalidation {
      case .removal: try await f.service.remove(f.owner.id)
      case .replacement: try await f.replaceOwnerSession()
      case .credentialRotation:
        let competing = try await f.service.beginRequest(owner: f.owner, scope: .background)
        try await f.service.commitCookies(
          [CookieRecord(name: "ct0", value: "SYNTHETIC-NEWER", domain: ".x.com")],
          from: #require(URL(string: "https://x.com/home")), request: competing)
        await f.service.finishRequest(competing)
      }
    }
    if invalidation == .credentialRotation {
      try await operation.run(f, transport: transport)
      #expect(await transport.sent.count == 1)
      return
    }
    let failure = await #expect(
      throws: RequestFailure.self, "An invalidated publish request must not commit"
    ) {
      try await operation.run(f, transport: transport)
    }
    guard case .superseded = failure else {
      Issue.record("Expected a superseded request")
      return
    }
    #expect(await transport.sent.count == 1)
  }
}

private actor CommunityScopeCounter {
  private(set) var claims = 0
  private var preparations = 0
  func claim() { claims += 1 }
  func preparation() -> Int {
    preparations += 1
    return preparations
  }
}
private actor CommunityScopeTransport: HTTPTransport {
  let member: Bool
  let beforeCreateResponse: @Sendable () async throws -> Void
  private(set) var sent: [URLRequest] = []
  init(member: Bool, beforeCreateResponse: @escaping @Sendable () async throws -> Void = {}) {
    self.member = member
    self.beforeCreateResponse = beforeCreateResponse
  }
  func send(_ request: URLRequest, maximumBytes: Int) async throws -> NetworkResponse {
    sent.append(request)
    let body: Data
    if request.url?.path.contains("CommunitiesFetchOneQuery") == true {
      let community: JSONValue = .object([
        "__typename": .string("Community"), "id_str": .string("synthetic-community"),
        "name": .string("Synthetic Community"), "role": .string(member ? "Member" : "NonMember"),
        "join_policy": .string("Open"), "rules": .array([]),
        "actions": .object([
          "join_action_result": .object([
            "__typename": .string(
              member ? "CommunityJoinActionUnavailable" : "CommunityJoinAction"),
            "reason": .string(member ? "ViewerIsMember" : "SyntheticNonMember"),
          ]),
          "leave_action_result": .object(["__typename": .string("CommunityLeaveAction")]),
        ]),
      ])
      body = try JSONEncoder().encode(
        JSONValue.object(["data": .object(["communityResults": .object(["result": community])])]))
    } else {
      try await beforeCreateResponse()
      body = PublishScopeOperation.create.response
    }
    return NetworkResponse(url: try #require(request.url), status: 200, headers: [:], body: body)
  }
}
@MainActor struct CommunityRequestScopeTests {
  private func publisher(
    _ f: PublishScopeFixture, transport: CommunityScopeTransport,
    material: PublishScopeMaterial = PublishScopeMaterial()
  ) throws -> LivePostPublisher {
    let clock = MonotonicRequestClock()
    let pipeline = RequestPipeline(
      transport: transport,
      scheduler: try RequestScheduler(maximumRequests: 10, maximumPerOrigin: 5, clock: clock),
      clock: clock, gate: PublishScopeGate(),
      random: { 0.5 })
    return LivePostPublisher(
      context: LiveRequestContext(
        service: f.service, pipeline: pipeline, challenges: ChallengeCoordinator(),
        webClient: material,
        transactions: BrowserMaterialCache(generator: PublishScopeTransactions())),
      catalog: ReviewedPublishingCatalog()
    )
  }
  private var target: CommunityDraftTarget {
    CommunityDraftTarget(id: "synthetic-community", name: "Synthetic Community", broadcast: true)
  }
  /// The composer read the community; the create itself is one request, claimed once and
  /// confirmed by the post X returns.
  @Test func aCommunityCreateIsOneClaimedRequestWithTheExactBody() async throws {
    let f = try await PublishScopeFixture.make()
    let counter = CommunityScopeCounter()
    let transport = CommunityScopeTransport(member: true)
    let value = try publisher(f, transport: transport)
    #expect(
      try await value.createCommunityPost(
        text: "A synthetic observation.", target: target, owner: f.owner,
        beforeSend: { await counter.claim() }) == PostIdentity(postID: "synthetic-post"))
    #expect(await counter.claims == 1)
    let requests = await transport.sent
    #expect(requests.count == 1)
    let body = try JSONDecoder().decode(JSONValue.self, from: #require(requests.last?.httpBody))
    #expect(body.at(["variables", "broadcast"]) == .bool(true))
    #expect(
      body.at(["variables", "semantic_annotation_ids"])?.arrayValue?.first?.at(["entity_id"])
        == .string(target.id))
    #expect(body.at(["variables", "community_id"]) == nil)
  }
  @Test func selectionDuringCreatePreparationKeepsTheCapturedAccount() async throws {
    let f = try await PublishScopeFixture.make()
    let counter = CommunityScopeCounter()
    let transport = CommunityScopeTransport(member: true)
    let material = PublishScopeMaterial {
      if await counter.preparation() == 1 { try await f.service.select(f.other) }
    }
    let value = try publisher(f, transport: transport, material: material)
    #expect(
      try await value.createCommunityPost(
        text: "A synthetic observation.", target: target, owner: f.owner,
        beforeSend: { await counter.claim() }) == PostIdentity(postID: "synthetic-post"))
    #expect(await counter.claims == 1)
    let requests = await transport.sent
    #expect(requests.count == 1)
    #expect(
      requests.allSatisfy {
        $0.value(forHTTPHeaderField: "Cookie")?.contains("twid=u%3D100001") == true
      })
  }
  @Test func alreadyIssuedCreateKeepsItsCapturedAccountWhenSelectionChanges() async throws {
    let f = try await PublishScopeFixture.make()
    let counter = CommunityScopeCounter()
    let transport = CommunityScopeTransport(member: true) { try await f.service.select(f.other) }
    let value = try publisher(f, transport: transport)
    #expect(
      try await value.createCommunityPost(
        text: "A synthetic observation.", target: target, owner: f.owner,
        beforeSend: { await counter.claim() }) == PostIdentity(postID: "synthetic-post"))
    #expect(await counter.claims == 1)
    let requests = await transport.sent
    #expect(requests.count == 1)
    #expect(
      requests.allSatisfy {
        $0.value(forHTTPHeaderField: "Cookie")?.contains("twid=u%3D100001") == true
      })
    #expect(f.service.current?.activeAccount == f.other)
  }
}
