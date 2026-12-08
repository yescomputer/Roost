import Foundation
import RoostDomain
import RoostIdentity
import RoostLive
import RoostNetworking
import RoostPlatform
import RoostProtocol
import RoostTestSupport
import Synchronization
import Testing

enum ProfileServiceFault: String, CaseIterable, Sendable {
  case none, materialOffline, materialEnvelope, headerOffline, headerInvalid, notFollowed,
    unknownFollowing
  case refused200, refused4xx, timeout, disconnect, cancelled, partialACK, malformedACK, missingACK
  case readFailure, mismatch, missingReadField, wrongReadTarget
}
actor ProfileServiceTransport: HTTPTransport {
  var fault: ProfileServiceFault
  let ownerID: String
  let targetID = "SYNTHETIC-target"
  var following: Bool? = true
  var retweets = true
  var reads = 0
  var writes = 0
  var requests: [URLRequest] = []
  var afterRead: @Sendable (Int) async throws -> Void = { _ in }
  var afterWrite: @Sendable () async throws -> Void = {}
  var afterAnyRead: @Sendable (String) async throws -> Void = { _ in }
  var readOverride: JSONValue?
  var aboutOverride: JSONValue?
  var contextOverride: JSONValue?
  init(_ fault: ProfileServiceFault, ownerID: String) {
    self.fault = fault
    self.ownerID = ownerID
  }
  func configure(fault: ProfileServiceFault = .none, retweets: Bool? = nil) {
    self.fault = fault
    if let retweets { self.retweets = retweets }
  }
  func configureFollowing(_ value: Bool?) { following = value }
  func configureRead(_ action: @escaping @Sendable (Int) async throws -> Void) {
    afterRead = action
  }
  func configureWrite(_ action: @escaping @Sendable () async throws -> Void) { afterWrite = action }
  func configureAnyRead(_ action: @escaping @Sendable (String) async throws -> Void) {
    afterAnyRead = action
  }
  func overrides(relationship: JSONValue? = nil, about: JSONValue? = nil, context: JSONValue? = nil)
  {
    readOverride = relationship
    aboutOverride = about
    contextOverride = context
  }
  func relationship(_ retweets: Bool?, following: Bool? = true, target: String? = nil) -> JSONValue
  {
    var source: [String: JSONValue] = ["id_str": .string(ownerID)]
    if let following { source["following"] = .bool(following) }
    if let retweets { source["want_retweets"] = .bool(retweets) }
    return .object([
      "relationship": .object([
        "source": .object(source), "target": .object(["id_str": .string(target ?? targetID)]),
      ])
    ])
  }
  func send(_ request: URLRequest, maximumBytes: Int) async throws -> NetworkResponse {
    requests.append(request)
    let url = try #require(request.url)
    let body: JSONValue
    var status = 200
    if request.httpMethod == "POST" {
      writes += 1
      let fields =
        URLComponents(
          string: "https://example.invalid/?"
            + (String(data: request.httpBody ?? Data(), encoding: .utf8) ?? ""))?.queryItems ?? []
      let desired = fields.first { $0.name == "retweets" }?.value == "true"
      retweets = desired
      try await afterWrite()
      switch fault {
      case .refused200, .refused4xx:
        status = fault == .refused4xx ? 403 : 200
        body = .object(["errors": .array([.object(["code": .integer(186)])])])
      case .timeout: throw URLError(.timedOut)
      case .disconnect: throw URLError(.networkConnectionLost)
      case .cancelled: throw CancellationError()
      case .partialACK:
        body = .object(
          (relationship(!desired).objectValue ?? [:]).merging([
            "errors": .array([.object(["code": .integer(186)])])
          ]) { _, new in new })
      case .malformedACK:
        return NetworkResponse(url: url, status: 200, body: Data("{SYNTHETIC".utf8))
      case .missingACK: body = .object([:])
      default: body = relationship(!desired)  // The observed ACK deliberately echoes the OLD value.
      }
    } else if url.path.hasSuffix("friendships/list.json") {
      reads += 1
      if writes > 0 && fault == .readFailure { throw URLError(.timedOut) }
      let value = writes > 0 && fault == .mismatch ? !retweets : retweets
      body =
        readOverride
        ?? .array([
          relationship(
            writes > 0 && fault == .missingReadField ? nil : value,
            following: fault == .notFollowed ? false : fault == .unknownFollowing ? nil : following,
            target: writes > 0 && fault == .wrongReadTarget ? "SYNTHETIC-wrong" : nil)
        ])
      try await afterRead(reads)  // The response has already formed; newer HTTP reads remain free.
    } else if url.lastPathComponent == "AboutAccountQuery" {
      body =
        aboutOverride
        ?? .object([
          "data": .object([
            "user_result_by_screen_name": .object([
              "result": .object([
                "__typename": .string("User"), "rest_id": .string(targetID),
                "core": .object(["screen_name": .string("synthetic")]),
                "about_profile": .object([
                  "account_based_in": .string("SYNTHETIC place"),
                  "username_changes": .object(["count": .string("0")]),
                  "source": .string("SYNTHETIC source"),
                ]),
              ])
            ])
          ])
        ])
      try await afterAnyRead("about")
    } else if url.path.hasSuffix("friends/following/list.json") {
      body =
        contextOverride
        ?? .object([
          "users": .array([
            .object([
              "id_str": .string("SYNTHETIC-person"), "name": .string("SYNTHETIC Person"),
              "screen_name": .string("synthetic"),
            ])
          ]), "total_count": .integer(7), "next_cursor_str": .string("0"),
        ])
      try await afterAnyRead("context")
    } else {
      throw URLError(.badURL)
    }
    return NetworkResponse(url: url, status: status, body: try JSONEncoder().encode(body))
  }
}

@MainActor struct ProfileServiceTestSystem {
  let base: UnsentTestSystem
  let transport: ProfileServiceTransport
  let context: LiveRequestContext
  let source: LiveProfileRelationships
  let details: LiveProfileDetails
  let store: TimelineStore
  var owner: AccountRef { base.owner }
  var target: UserIdentity { UserIdentity(userID: "SYNTHETIC-target") }
  static func make(
    _ fault: ProfileServiceFault = .none, admission: (any DebugRequestAdmission)? = nil,
    scheduler: RequestScheduler? = nil
  ) async throws -> Self {
    let base = try await UnsentTestSystem.make()
    let transport = ProfileServiceTransport(fault, ownerID: base.owner.id.userID)
    let materialFault: PostActionFault =
      fault == .materialOffline
      ? .materialOffline : fault == .materialEnvelope ? .materialEnvelope : .none
    let transactionFault: PostActionFault =
      fault == .headerOffline ? .headerOffline : fault == .headerInvalid ? .headerInvalid : .none
    let material = PostActionTestMaterial(materialFault)
    material.ready.withLock { $0 = true }
    var pipeline = RequestPipeline(
      transport: transport,
      scheduler: try scheduler ?? RequestScheduler(maximumRequests: 100, maximumPerOrigin: 20))
    if let admission { pipeline = pipeline.withDebugAdmission(admission) }
    let context = LiveRequestContext(
      service: base.accounts, pipeline: pipeline, webClient: material,
      transactions: BrowserMaterialCache(
        generator: PostActionTestTransactions(fault: transactionFault)))
    let store = TimelineStore(observations: context.observations)
    return Self(
      base: base, transport: transport, context: context,
      source: LiveProfileRelationships(context: context),
      details: LiveProfileDetails(context: context), store: store)
  }
  func bind(_ timeline: TimelineKind = .user, child: String? = nil, account: AccountRef? = nil)
    async throws -> TimelineBinding
  {
    let owner = account ?? self.owner
    let query = QueryIdentity(
      account: owner.id, timeline: timeline, owner: target.userID, child: child)
    let binding = try await store.bind(slotID: UUID(), query: query, account: owner)
    let ticket = try await store.begin(.refresh, binding: binding)
    var user = UserPatch(id: target, fetchedAt: Date())
    user.name = .value("SYNTHETIC Target")
    user.username = .value("synthetic")
    var delta = EntityDelta()
    delta.users = [user]
    let entry = TimelineEntry(
      id: EntryIdentity(query: query, entryID: "SYNTHETIC-user"), sortIndex: "1",
      content: .item(.user(target)))
    try await store.commit(
      NormalizedBatch(
        entities: delta,
        patch: TimelinePatch(
          query: query, direction: .refresh, instructions: [.add([entry])], cursors: [:]),
        issues: []), ticket: ticket,
      lease: RequestLease(
        credential: CredentialRef(account: owner, audience: .xWeb, mode: .cookie, revision: 1),
        queryGeneration: ticket.generation))
    return binding
  }
}
