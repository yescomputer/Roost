import CryptoKit
import Foundation
import ImageIO
import RoostContracts
import RoostCredentials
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

@testable import RoostApplication
@testable import RoostLive
@testable import RoostNetworking
@testable import RoostPlatform
@testable import RoostSynthetic

@MainActor struct ListManagementPipelineTests {
  private let fields = ListDetails(name: "Reading", description: "Useful voices", isPrivate: true)
  private struct Material: WebClientMaterialProviding {
    func material(for owner: AccountRef, profile: BrowserProfile) async throws -> WebClientMaterial
    {
      WebClientMaterial(
        bearer: "SYNTHETIC-WEB", sessionUserID: owner.id.userID,
        scriptURL: URL(string: "https://abs.twimg.com/responsive-web/client-web/main.0a.js")!)
    }
    func discard(_ account: AccountID) async {}
  }
  private func setup(_ f: Fixture, transport: any HTTPTransport, root: URL)
    async throws -> (LiveListManagement, ListCreationJournal, ListDeletionJournal, AccountRef)
  {
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let creation = ListCreationJournal(root: try ApplicationSupportRoot.temporaryForTesting(root))
    let deletion = ListDeletionJournal(root: try ApplicationSupportRoot.temporaryForTesting(root))
    try await creation.synchronize([owner])
    try await deletion.synchronize([owner])
    let pipeline =
      RequestPipeline(
        transport: transport, scheduler: try RequestScheduler())
    return (
      LiveListManagement(
        context: LiveRequestContext(
          service: f.service, pipeline: pipeline, webClient: Material(),
          transactions: BrowserMaterialCache(
            generator: SyntheticTransactions(fetches: MaterialFetches()))),
        journal: creation,
        deletionJournal: deletion
      ), creation, deletion, owner
    )
  }
  private func response(
    _ contract: String = "RWEB-012", data: [String: Any], errors: [[String: Any]] = []
  ) throws -> NetworkResponse {
    let id = try #require(EndpointID(rawValue: contract + ".web.1"))
    let url = try #require(EndpointRegistry.bundled.reviewed(id)?.baseURL)
    return NetworkResponse(
      url: url, status: 200,
      body: try JSONSerialization.data(withJSONObject: ["data": data, "errors": errors]))
  }
  private func header(
    _ contract: String = "RWEB-012", owner: String = "100001", name: String = "Reading",
    privacy: Bool = true,
    errors: [[String: Any]] = []
  ) throws -> NetworkResponse {
    try response(
      contract,
      data: [
        "list": [
          "id_str": "synthetic-list", "name": name, "description": "Useful voices",
          "mode": privacy ? "Private" : "Public", "member_count": 0,
          "user_results": [
            "result": [
              "__typename": "User", "rest_id": owner, "core": ["screen_name": "synthetic_owner"],
            ]
          ],
        ]
      ], errors: errors)
  }
  private func root() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  }

  @Test
  func createIsConfirmedByItsResponseWithoutAReadAndLeavesNothingToResume() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    let transport = ScriptedTransport([try header("RWEB-027")])
    let (manager, journal, _, owner) = try await setup(f, transport: transport, root: root)
    #expect(try await manager.create(fields, owner: owner).id == "synthetic-list")
    #expect(try await journal.receipt(owner: owner)?.listID == "synthetic-list")
    #expect(try await journal.receipt(owner: owner)?.confirmed == true)
    let sent = await transport.sent
    #expect(sent.map(\.httpMethod) == ["POST"])
    let body = try JSONDecoder().decode(JSONValue.self, from: #require(sent[0].httpBody))
    #expect(body.at(["variables", "isPrivate"]) == .bool(true))
    #expect(Set(try #require(body.objectValue).keys) == ["variables", "features", "queryId"])
    let retry = ScriptedTransport([])
    let (cold, _, _, _) = try await setup(f, transport: retry, root: root)
    #expect(try await cold.resumeCreation(owner: owner) == nil)
    #expect(await retry.sent.isEmpty)
  }

  @Test func lostCreateResponseCannotReplayAndExplicitIdentityRecoveryChecksOwnerAndFields()
    async throws
  {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    let transport = ScriptedTransport([])
    let (manager, journal, _, owner) = try await setup(f, transport: transport, root: root)
    await #expect(throws: (any Error).self) { try await manager.create(fields, owner: owner) }
    await #expect(throws: ListManagementError.uncertainCreation) {
      try await manager.create(fields, owner: owner)
    }
    #expect(await transport.sent.count == 1)
    #expect(try await journal.receipt(owner: owner)?.listID == nil)
    let recovery = ScriptedTransport([
      try header(owner: "other"), try header(name: "Another"), try header(),
    ])
    let (cold, _, _, _) = try await setup(f, transport: recovery, root: root)
    await #expect(throws: ListManagementError.notOwner) {
      try await cold.recoverCreation("synthetic-list", owner: owner)
    }
    await #expect(throws: ListManagementError.unconfirmed) {
      try await cold.recoverCreation("synthetic-list", owner: owner)
    }
    #expect(try await cold.recoverCreation("synthetic-list", owner: owner).id == "synthetic-list")
    #expect(try await journal.receipt(owner: owner)?.confirmed == true)
    #expect(await recovery.sent.map(\.httpMethod) == ["GET", "GET", "GET"])
  }

  @Test func updateIsConfirmedByItsResponseAndRejectsUnrelatedPartialServiceErrors() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    let new = ListDetails(name: "New reading", description: fields.description, isPrivate: false)
    let transport = ScriptedTransport([
      try header(
        "RWEB-029", name: new.name, privacy: false,
        errors: [["code": 214, "path": ["list", "default_banner_media_results", "result"]]])
    ])
    let (manager, _, _, owner) = try await setup(f, transport: transport, root: root)
    #expect(
      try await manager.update("synthetic-list", details: new, owner: owner).isPrivate == false)
    #expect(await transport.sent.map(\.httpMethod) == ["POST"])
    let wrong = ScriptedTransport([
      try header(
        "RWEB-029", name: new.name, privacy: false,
        errors: [["code": 214, "path": ["list", "user_results", "result"]]])
    ])
    let (blocked, _, _, _) = try await setup(f, transport: wrong, root: root)
    await #expect(throws: (any Error).self) {
      try await blocked.update("synthetic-list", details: new, owner: owner)
    }
    #expect(await wrong.sent.map(\.httpMethod) == ["POST"])
    let notOwner = ScriptedTransport([
      try header("RWEB-029", owner: "other", name: new.name, privacy: false)
    ])
    let (restricted, _, _, _) = try await setup(f, transport: notOwner, root: root)
    // The response names another owner; the sender reports it as an invalid answer.
    await #expect(throws: (any Error).self) {
      try await restricted.update("synthetic-list", details: new, owner: owner)
    }
    #expect(await notOwner.sent.map(\.httpMethod) == ["POST"])
  }

  @Test(arguments: [false, true]) func membershipIsConfirmedByTheMemberWriteResponse(
    desired: Bool
  ) async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    let contract = desired ? "RWEB-030" : "RWEB-031"
    let transport = ScriptedTransport([try header(contract)])
    let (manager, _, _, owner) = try await setup(f, transport: transport, root: root)
    let list = try await manager.setMember(
      desired, user: UserIdentity(userID: "200001"), list: "synthetic-list", owner: owner)
    #expect(list.id == "synthetic-list")
    // One write: no member directory pages and no list read before or after it.
    let sent = await transport.sent
    #expect(sent.map(\.httpMethod) == ["POST"])
    let body = try JSONDecoder().decode(JSONValue.self, from: #require(sent[0].httpBody))
    #expect(body.at(["variables", "listId"]) == .string("synthetic-list"))
    #expect(body.at(["variables", "userId"]) == .string("200001"))
    let foreign = ScriptedTransport([try header(contract, owner: "other")])
    let (restricted, _, _, _) = try await setup(f, transport: foreign, root: root)
    await #expect(throws: (any Error).self) {
      try await restricted.setMember(
        desired, user: UserIdentity(userID: "200001"), list: "synthetic-list", owner: owner)
    }
    #expect(await foreign.sent.map(\.httpMethod) == ["POST"])
  }

  @Test func deletionIsConfirmedByItsAcknowledgementAndNeverSentAgain() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    let transport = ScriptedTransport([try response("RWEB-032", data: ["list_delete": "Done"])])
    let (manager, _, journal, owner) = try await setup(f, transport: transport, root: root)
    try await manager.delete("synthetic-list", owner: owner)
    #expect(try await journal.deletion(list: "synthetic-list", owner: owner)?.acknowledged == true)
    #expect(try await journal.deletion(list: "synthetic-list", owner: owner)?.confirmed == true)
    let sent = await transport.sent
    #expect(sent.map(\.httpMethod) == ["POST"])
    let body = try JSONDecoder().decode(JSONValue.self, from: #require(sent[0].httpBody))
    #expect(Set(try #require(body.objectValue).keys) == ["variables", "queryId"])
    #expect(body.at(["features"]) == nil)
    let retry = ScriptedTransport([])
    let (cold, _, _, _) = try await setup(f, transport: retry, root: root)
    #expect(try await cold.resumeDeletion("synthetic-list", owner: owner))
    try await cold.delete("synthetic-list", owner: owner)
    #expect(await retry.sent.isEmpty)
  }

  @Test func gateRefusalAndClaimFailureSendNothingAndDoNotLeaveAnUnsentCreation() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    let transport = ScriptedTransport([])
    let (_, _, _, owner) = try await setup(
      f, transport: transport, root: root)
    let record = try #require(EndpointRegistry.bundled.reviewed(.rweb012Web1))
    let browser = try #require(f.service.browserProfile(for: owner))
    let endpoint = try record.writeEndpoint(
      url: #require(record.baseURL), browser: browser, graphQL: true, maximumBytes: 1024,
      timeout: "test")
    let sender = LiveRequestSender(
      service: f.service,
      pipeline: RequestPipeline(
        transport: transport, scheduler: try RequestScheduler()),
      webClient: Material(), transactions: nil, responses: nil, report: nil)
    await #expect(throws: ListManagementError.corruptJournal) {
      let _: JSONValue = try await sender.send(
        endpoint, bearer: .webClient, owner: owner, browser: browser,
        challengePolicy: .stopWithoutReplay,
        beforeSend: { throw ListManagementError.corruptJournal }, record: { _, _ in },
        build: { URLRequest(url: record.baseURL!) }, decode: { try #require($0.data) })
    }
    #expect(await transport.sent.isEmpty)
  }
}

@MainActor struct SyntheticListManagementTests {
  @Test func newlyCreatedEmptyListDoesNotBorrowHomePostsAndServerStateSurvivesColdRestart()
    async throws
  {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let server = try SyntheticListManagement(service: f.service, root: root)
    let details = ListDetails(name: "Reading", description: "Useful voices", isPrivate: true)
    let list = try await server.create(details, owner: owner)
    let cold = try SyntheticListManagement(service: f.service, root: root)
    #expect(try await cold.read(list.id, owner: owner) == list)
    let store = TimelineStore()
    let reader = TimelineReader(
      store: store, cache: try TimelineFileCache(root: root),
      source: SyntheticTimelineDataSource(
        service: f.service, challenges: ChallengeCoordinator(), lists: cold))
    await reader.synchronizeAccount(owner)
    let binding = try await reader.open(
      slotID: UUID(),
      query: QueryIdentity(account: owner.id, timeline: .list, owner: list.id), account: owner)
    let previous = try await store.begin(.refresh, binding: binding)
    let stale = TimelineEntry(
      id: EntryIdentity(query: binding.query, entryID: "stale-fixture"), sortIndex: "1",
      content: .item(.label("Old fixture content")))
    try await store.commit(
      NormalizedBatch(
        entities: EntityDelta(),
        patch: TimelinePatch(
          query: binding.query,
          direction: .refresh, instructions: [.add([stale])], cursors: [:]), issues: []),
      ticket: previous,
      lease: RequestLease(
        credential: CredentialRef(account: owner, audience: .xWeb, mode: .cookie, revision: 1),
        queryGeneration: previous.generation))
    _ = try await reader.load(.refresh, binding: binding)
    let snapshot = try await store.snapshot(binding)
    #expect(snapshot.posts.isEmpty)
    #expect(snapshot.state.entries.count == 1)
    #expect(snapshot.state.entries.first?.content == .item(.list(list)))
    await reader.close(binding)
  }
}

@MainActor struct PostManagementPipelineTests {
  private struct Material: WebClientMaterialProviding {
    func material(for owner: AccountRef, profile: BrowserProfile) async throws -> WebClientMaterial
    {
      WebClientMaterial(
        bearer: "SYNTHETIC-WEB", sessionUserID: owner.id.userID,
        scriptURL: URL(string: "https://abs.twimg.com/responsive-web/client-web/main.0a.js")!)
    }
    func discard(_ account: AccountID) async {}
  }
  private func response(_ contract: String, _ data: [String: Any], status: Int = 200) throws
    -> NetworkResponse
  {
    let id = try #require(EndpointID(rawValue: contract + ".web.1"))
    let record = try #require(EndpointRegistry.bundled.reviewed(id))
    return NetworkResponse(
      url: try #require(record.baseURL), status: status,
      body: try JSONSerialization.data(withJSONObject: ["data": data]))
  }
  private func detail(
    mode: String? = nil, author: String = "100001", reply: Bool = false,
    community: Bool = false, postID: String = "synthetic-root",
    conversation: String = "synthetic-root", disclosure: [String: Any]? = nil,
    wrapped: Bool = false
  ) throws -> NetworkResponse {
    var legacy: [String: Any] = [
      "id_str": postID, "user_id_str": author,
      "conversation_id_str": conversation, "full_text": "Synthetic root", "entities": [:],
    ]
    if reply {
      legacy["in_reply_to_status_id_str"] = "synthetic-parent"
      legacy["in_reply_to_user_id_str"] = author
    }
    var tweet: [String: Any] = [
      "__typename": "Tweet", "rest_id": postID,
      "core": ["user_results": ["result": ["rest_id": author]]], "legacy": legacy,
    ]
    if let mode { tweet["conversation_control_details"] = ["mode": mode] }
    if let disclosure { tweet["content_disclosure"] = disclosure }
    if community {
      tweet["community_results"] = [
        "result": ["__typename": "Community", "id_str": "synthetic-community"]
      ]
    }
    let result: [String: Any]
    if wrapped {
      var inner = tweet
      inner.removeValue(forKey: "__typename")
      result = [
        "__typename": "TweetWithVisibilityResults", "tweet": inner,
        "mediaVisibilityResults": [
          "blurred_image_interstitial": ["text": ["text": "Synthetic content warning"]]
        ],
      ]
    } else {
      result = tweet
    }
    return try response(
      "XGQL-440",
      [
        "threaded_conversation_with_injections_v2": [
          "instructions": [
            [
              "type": "TimelineAddEntries",
              "entries": [
                [
                  "content": [
                    "itemContent": ["tweet_results": ["result": result]]
                  ]
                ]
              ],
            ]
          ]
        ]
      ])
  }
  private func capabilities(_ available: Bool = true) throws -> NetworkResponse {
    try response(
      "RWEB-033",
      [
        "get_conversation_control_settings": [
          "settings": [
            ["policy": "MyNetwork", "available": available]
          ]
        ]
      ])
  }
  private func profile(_ pin: String? = nil, author: String = "100001") throws -> NetworkResponse {
    let items: [String: Any] = pin.map { ["tweet_ids_str": [$0]] } ?? [:]
    return try response(
      "XGQL-438",
      [
        "user": [
          "result": [
            "__typename": "User",
            "rest_id": author, "pinned_items": items,
          ]
        ]
      ])
  }
  private func jsonBody(_ request: URLRequest?) throws -> [String: Any] {
    let data = try #require(request?.httpBody)
    return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
  }
  private func serviceError(_ code: Int, status: Int = 200) throws -> NetworkResponse {
    let record = try #require(EndpointRegistry.bundled.reviewed(.xgql440Web1))
    return NetworkResponse(
      url: try #require(record.baseURL), status: status,
      body: try JSONSerialization.data(
        withJSONObject: ["errors": [["code": code, "message": "Synthetic"]]]))
  }
  private func disclosureManager(
    _ service: AccountService, _ transport: any HTTPTransport
  ) throws -> LivePostDisclosureManager {
    let pipeline = RequestPipeline(transport: transport, scheduler: try RequestScheduler())
    let transactions = BrowserMaterialCache(
      generator: SyntheticTransactions(fetches: MaterialFetches()))
    let context = LiveRequestContext(
      service: service, pipeline: pipeline, webClient: Material(), transactions: transactions)
    return LivePostDisclosureManager(
      context: context, verifier: LiveThreadPostVerifier(context: context, scope: .page))
  }
  private func disclosure(ai: Bool, paid: Bool, source: String? = nil) -> [String: Any] {
    var value: [String: Any] = [:]
    if ai {
      var generated: [String: Any] = ["has_ai_generated_media": true]
      if let source { generated["ai_generated_detection_source"] = source }
      value["ai_generated_disclosure"] = generated
    }
    if paid { value["advertising_disclosure"] = ["is_paid_promotion": true] }
    return value
  }
  private func setup(_ service: AccountService, _ transport: any HTTPTransport) throws
    -> (LiveReplyPermissions, LiveProfilePostPinning, LiveHiddenReplies)
  {
    let pipeline =
      RequestPipeline(
        transport: transport,
        scheduler: try RequestScheduler())
    let transactions = BrowserMaterialCache(
      generator: SyntheticTransactions(fetches: MaterialFetches()))
    let verifier = LiveThreadPostVerifier(
      context: LiveRequestContext(
        service: service, pipeline: pipeline, webClient: Material(), transactions: transactions),
      scope: .page
    )
    return (
      LiveReplyPermissions(
        context: LiveRequestContext(
          service: service, pipeline: pipeline, webClient: Material(), transactions: transactions),
        verifier: verifier
      ),
      LiveProfilePostPinning(
        context: LiveRequestContext(
          service: service, pipeline: pipeline, webClient: Material(), transactions: transactions),
        verifier: verifier
      ),
      LiveHiddenReplies(
        context: LiveRequestContext(
          service: service, pipeline: pipeline, webClient: Material(), transactions: transactions),
        verifier: verifier
      )
    )
  }
  private func target(_ f: Fixture) throws -> PostManagementTarget {
    PostManagementTarget(
      owner: try #require(f.service.current?.accounts.first?.reference),
      post: PostIdentity(postID: "synthetic-root"))
  }
  @Test(arguments: [ReplyPermission.following, .everyone])
  func replyChangeUsesExactBodyAndIsConfirmedByItsAcknowledgement(desired: ReplyPermission)
    async throws
  {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let contract = desired == .following ? "RWEB-034" : "RWEB-035"
    let root =
      desired == .following ? "tweet_conversation_control_put" : "tweet_conversation_control_delete"
    let transport = ScriptedTransport([try response(contract, [root: "Done"])])
    let service = try setup(f.service, transport).0
    let result = try await service.change(desired, target: target(f))
    #expect(result.control == desired.control)
    // One write and no detail before or after it.
    let sent = await transport.sent
    #expect(sent.map(\.httpMethod) == ["POST"])
    let bodyData = try #require(sent[0].httpBody)
    let decoded = try JSONSerialization.jsonObject(with: bodyData)
    let body = try #require(decoded as? [String: Any])
    #expect(Set(body.keys) == ["variables", "queryId"])
    let variables = try #require(body["variables"] as? [String: Any])
    #expect(variables["tweet_id"] as? String == "synthetic-root")
    #expect(Set(variables.keys) == (desired == .following ? ["tweet_id", "mode"] : ["tweet_id"]))
    if desired == .following { #expect(variables["mode"] as? String == "Community") }
    #expect(sent[0].value(forHTTPHeaderField: "x-client-transaction-id") != nil)
    #expect(sent[0].value(forHTTPHeaderField: "x-csrf-token") == "SYNTHETIC-CSRF")
  }
  @Test func replyRefreshReadsThePostAndTheCapabilityTogether() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let transport = ScriptedTransport(routing: [try detail(mode: "Community"), try capabilities()])
    let snapshot = try await setup(f.service, transport).0.refresh(target(f))
    #expect(snapshot.control == .accountsYouFollow && snapshot.canChange)
    let sent = await transport.sent
    #expect(sent.count == 2 && sent.allSatisfy { $0.httpMethod == "GET" })
    let capability = try #require(sent.first { $0.url?.path == capabilitiesPath })
    let url = try #require(capability.url)
    #expect(
      URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        == [URLQueryItem(name: "variables", value: "{}")])
  }
  private var capabilitiesPath: String? { try? capabilities().url.path }
  @Test(arguments: [
    "other-author", "reply", "community", "unsupported", "capability-unavailable",
  ])
  func replyRefreshReportsIneligiblePostsAndClosedCapabilities(_ scenario: String) async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let transport = ScriptedTransport(routing: [
      try detail(
        mode: scenario == "unsupported" ? "UnknownFuturePolicy" : nil,
        author: scenario == "other-author" ? "another" : "100001",
        reply: scenario == "reply", community: scenario == "community"),
      try capabilities(scenario != "capability-unavailable"),
    ])
    let service = try setup(f.service, transport).0
    if ["other-author", "reply", "community"].contains(scenario) {
      await #expect(throws: (any Error).self) { try await service.refresh(target(f)) }
    } else {
      let snapshot = try await service.refresh(target(f))
      if scenario == "unsupported" {
        #expect(snapshot.control != .everyone && snapshot.control != .accountsYouFollow)
      } else {
        #expect(!snapshot.canChange)
      }
    }
    #expect(await transport.sent.allSatisfy { $0.httpMethod == "GET" })
  }
  @Test func anAcknowledgementOtherThanDoneCannotConfirmReplyChange() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let transport = ScriptedTransport([
      try response("RWEB-034", ["tweet_conversation_control_put": "Unknown"])
    ])
    let service = try setup(f.service, transport).0
    await #expect(throws: (any Error).self) {
      try await service.change(.following, target: target(f))
    }
    #expect(await transport.sent.map(\.httpMethod) == ["POST"])
  }
  @Test func replyChangeTreatsSentBusinessRefusalAsRefused() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    // A complete write response with an explicit business code is a definite refusal.
    let writeRefusal = ScriptedTransport([try serviceError(496)])
    let writeService = try setup(f.service, writeRefusal).0
    let writeFailure = await #expect(throws: PostManagementError.self) {
      _ = try await writeService.change(.following, target: target(f))
    }
    #expect(writeFailure?.failure == .refused(496))
    let httpRefusal = ScriptedTransport([try serviceError(403, status: 403)])
    let httpService = try setup(f.service, httpRefusal).0
    let httpFailure = await #expect(throws: PostManagementError.self) {
      _ = try await httpService.change(.following, target: target(f))
    }
    #expect(httpFailure?.failure == .refused(403))
    // A connection failure without proof that the body stayed local is unknown; the DNS
    // failure case is covered by preSendResolutionFailureIsANetworkFailure.
    let noWrite = ScriptedTransport([])
    let noWriteService = try setup(f.service, noWrite).0
    let noWriteFailure = await #expect(throws: PostManagementError.self) {
      _ = try await noWriteService.change(.following, target: target(f))
    }
    #expect(noWriteFailure?.failure == .unknown)
  }
  @Test func postDispatchTimeoutsAreUnknownButACompleteRefusalIsRefused() {
    let dispatched = LiveReplyPermissions.preAck(
      RequestFailure.superseded, wasDispatched: true)
    #expect((dispatched as? PostManagementError)?.failure == .unknown)
    let preDispatch = LiveReplyPermissions.preAck(
      RequestFailure.superseded, wasDispatched: false)
    #expect((preDispatch as? PostManagementError)?.failure == .unavailable)
    let timeout = LiveReplyPermissions.preAck(
      RequestFailure.envelope(
        ErrorEnvelope(
          transportStatus: nil, transportFailure: .timeout, serviceErrors: [],
          decodeIssues: [], authMode: .cookie, credentialRevision: 1, partialData: false)),
      wasDispatched: true)
    #expect((timeout as? PostManagementError)?.failure == .unknown)
    let preDispatchNetwork = LiveReplyPermissions.preAck(
      RequestFailure.invalidRequest, wasDispatched: false)
    #expect((preDispatchNetwork as? PostManagementError)?.failure == .network)
    let localNetwork = LiveReplyPermissions.preAck(
      URLError(.notConnectedToInternet), wasDispatched: false)
    #expect((localNetwork as? PostManagementError)?.failure == .network)
    let refusal = LiveReplyPermissions.preAck(
      RequestFailure.envelope(
        ErrorEnvelope(
          transportStatus: 200, transportFailure: nil,
          serviceErrors: [ServiceError(code: 496)], decodeIssues: [], authMode: .cookie,
          credentialRevision: 1, partialData: false)),
      wasDispatched: false)
    #expect((refusal as? PostManagementError)?.failure == .refused(496))
    let dispatchedRefusal = LiveReplyPermissions.preAck(
      RequestFailure.envelope(
        ErrorEnvelope(
          transportStatus: 200, transportFailure: nil,
          serviceErrors: [ServiceError(code: 496)], decodeIssues: [], authMode: .cookie,
          credentialRevision: 1, partialData: false)),
      wasDispatched: true)
    #expect((dispatchedRefusal as? PostManagementError)?.failure == .refused(496))
    let dispatchedUnknownResponse = LiveReplyPermissions.preAck(
      RequestFailure.envelope(
        ErrorEnvelope(
          transportStatus: nil, transportFailure: .timeout, serviceErrors: [],
          decodeIssues: [], authMode: .cookie, credentialRevision: 1, partialData: false)),
      wasDispatched: true)
    #expect((dispatchedUnknownResponse as? PostManagementError)?.failure == .unknown)
    let partialRefusal = LiveReplyPermissions.preAck(
      RequestFailure.envelope(
        ErrorEnvelope(
          transportStatus: 200, transportFailure: nil,
          serviceErrors: [ServiceError(code: 496)], decodeIssues: [], authMode: .cookie,
          credentialRevision: 1, partialData: true)),
      wasDispatched: true)
    #expect((partialRefusal as? PostManagementError)?.failure == .unknown)
  }
  @Test func sentButUnacknowledgedTransportFailuresAreUnknown() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let replyTransport = WriteFailureTransport([], failure: URLError(.timedOut))
    let reply = try setup(f.service, replyTransport).0
    let replyFailure = await #expect(throws: PostManagementError.self) {
      _ = try await reply.change(.following, target: target(f))
    }
    #expect(replyFailure?.failure == .unknown)
    #expect(await replyTransport.writeCount == 1)
    let disclosureTransport = WriteFailureTransport([], failure: URLError(.timedOut))
    let manager = try disclosureManager(f.service, disclosureTransport)
    let managerFailure = await #expect(throws: PostManagementError.self) {
      _ = try await manager.changeDisclosure(
        ContentDisclosure(paidPromotion: true, aiGeneratedMedia: false), target: target(f))
    }
    #expect(managerFailure?.failure == .unknown)
    #expect(await disclosureTransport.writeCount == 1)
    // A connection lost after the write began is also unknown.
    let lostTransport = WriteFailureTransport([], failure: URLError(.networkConnectionLost))
    let lost = try setup(f.service, lostTransport).0
    let lostFailure = await #expect(throws: PostManagementError.self) {
      _ = try await lost.change(.following, target: target(f))
    }
    #expect(lostFailure?.failure == .unknown)
  }
  @Test func transportResolutionFailureAfterHandoffIsUnknown() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let replyTransport = WriteFailureTransport([], failure: URLError(.cannotFindHost))
    let reply = try setup(f.service, replyTransport).0
    let replyFailure = await #expect(throws: PostManagementError.self) {
      _ = try await reply.change(.following, target: target(f))
    }
    #expect(replyFailure?.failure == .unknown)
    let disclosureTransport = WriteFailureTransport([], failure: URLError(.cannotFindHost))
    let manager = try disclosureManager(f.service, disclosureTransport)
    let managerFailure = await #expect(throws: PostManagementError.self) {
      _ = try await manager.changeDisclosure(
        ContentDisclosure(paidPromotion: true, aiGeneratedMedia: false), target: target(f))
    }
    #expect(managerFailure?.failure == .unknown)
  }
  @Test func disclosureChangeIsConfirmedByItsAcknowledgementAndARefusalIsRefused() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let ack = try response("XGQL-118", ["tweet_add_content_disclosure_put": "Done"])
    let accepted = ScriptedTransport([ack])
    let acceptedManager = try disclosureManager(f.service, accepted)
    let result = try await acceptedManager.changeDisclosure(
      ContentDisclosure(paidPromotion: true, aiGeneratedMedia: false), target: target(f))
    #expect(result.disclosure.paidPromotion && !result.disclosure.aiGeneratedMedia)
    #expect(await accepted.sent.map(\.httpMethod) == ["POST"])
    let writeRefusal = ScriptedTransport([try serviceError(403)])
    let writeManager = try disclosureManager(f.service, writeRefusal)
    let writeError = await #expect(throws: PostManagementError.self) {
      _ = try await writeManager.changeDisclosure(
        ContentDisclosure(paidPromotion: true, aiGeneratedMedia: false), target: target(f))
    }
    #expect(writeError?.failure == .refused(403))
  }
  @Test func warnedOwnPostStillAllowsDisclosureManagementThroughItsWrapper() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let transport = ScriptedTransport([
      try detail(
        disclosure: disclosure(ai: true, paid: false, source: "UserDeclared"), wrapped: true),
      try response(
        "XGQL-119", ["tweet_add_content_disclosure_delete": "Done"]),
    ])
    let manager = try disclosureManager(f.service, transport)
    let target = try target(f)
    let current = try await manager.refreshDisclosure(target)
    #expect(current.disclosure.aiGeneratedMedia && current.disclosure.canEditDeclarations)
    let removed = try await manager.changeDisclosure(
      ContentDisclosure(paidPromotion: false, aiGeneratedMedia: false), target: target)
    #expect(!removed.disclosure.paidPromotion && !removed.disclosure.aiGeneratedMedia)
    let sent = await transport.sent
    #expect(sent.map(\.httpMethod) == ["GET", "POST"])
    #expect(sent[1].url?.absoluteString.contains("DeleteContentDisclosure") == true)
  }
  @Test func disclosureAddAndPartialRemovalUseTheObservedShapes() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let transport = ScriptedTransport([
      try response(
        "XGQL-118", ["tweet_add_content_disclosure_put": "Done"]),
      try response(
        "XGQL-118", ["tweet_add_content_disclosure_put": "Done"]),
    ])
    let manager = try disclosureManager(f.service, transport)
    let target = try target(f)
    let added = try await manager.changeDisclosure(
      ContentDisclosure(paidPromotion: true, aiGeneratedMedia: true), target: target)
    #expect(added.disclosure.paidPromotion && added.disclosure.aiGeneratedMedia)
    #expect(added.disclosure.canEditDeclarations)
    let removed = try await manager.changeDisclosure(
      ContentDisclosure(paidPromotion: false, aiGeneratedMedia: true), target: target)
    #expect(!removed.disclosure.paidPromotion && removed.disclosure.aiGeneratedMedia)
    let sent = await transport.sent
    #expect(sent.map(\.httpMethod) == ["POST", "POST"])
    #expect(sent[0].url?.absoluteString.contains("AddContentDisclosure") == true)
    let bodies = [try jsonBody(sent[0]), try jsonBody(sent[1])]
    let variables = try bodies.map { try #require($0["variables"] as? [String: Any]) }
    #expect(
      Set(variables[0].keys) == [
        "tweet_id", "ai_generated_disclosure", "advertising_disclosure",
      ])
    #expect(
      (variables[0]["ai_generated_disclosure"] as? [String: Any])?[
        "has_ai_generated_media"] as? Bool == true)
    #expect(Set(variables[1].keys) == ["tweet_id", "ai_generated_disclosure"])
    #expect(variables[1]["advertising_disclosure"] == nil)
  }
  @Test func disclosureRemovalOfTheLastDeclarationUsesDeleteAndForeignPostsFailTheirRead()
    async throws
  {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let transport = ScriptedTransport([
      try response(
        "XGQL-119", ["tweet_add_content_disclosure_delete": "Done"]),
      try detail(author: "another"),
    ])
    let manager = try disclosureManager(f.service, transport)
    let target = try target(f)
    let removed = try await manager.changeDisclosure(
      ContentDisclosure(paidPromotion: false, aiGeneratedMedia: false), target: target)
    #expect(!removed.disclosure.paidPromotion && !removed.disclosure.aiGeneratedMedia)
    await #expect(throws: (any Error).self) { try await manager.refreshDisclosure(target) }
    let sent = await transport.sent
    #expect(sent.map(\.httpMethod) == ["POST", "GET"])
    let deleteBody = try jsonBody(sent[0])
    #expect(Set(try #require(deleteBody["variables"] as? [String: Any]).keys) == ["tweet_id"])
    #expect(sent[0].url?.absoluteString.contains("DeleteContentDisclosure") == true)
  }

  @Test(arguments: [nil, "AutomatedDetection", "SYNTHETIC-future-source"] as [String?])
  func detectedOrUnattributedAIDisclosureReadsAsNotEditable(source: String?) async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let transport = ScriptedTransport([
      try detail(disclosure: disclosure(ai: true, paid: true, source: source))
    ])
    let manager = try disclosureManager(f.service, transport)
    let snapshot = try await manager.refreshDisclosure(target(f))
    #expect(!snapshot.disclosure.canEditDeclarations)
    let sent = await transport.sent
    #expect(sent.count == 1 && sent.first?.httpMethod == "GET")
  }
  @Test(arguments: [false, true])
  func pinAndUnpinAreConfirmedByTheirAcknowledgement(pinning: Bool) async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let contract = pinning ? "XGQL-379" : "XGQL-153"
    let acknowledgement: [String: Any] =
      pinning
      ? ["message": "Synthetic acknowledgement", "added_tweet_to_highlights": false]
      : ["message": "Synthetic acknowledgement"]
    let transport = ScriptedTransport([
      try response(contract, [pinning ? "pin_tweet" : "unpin_tweet": acknowledgement])
    ])
    let service = try setup(f.service, transport).1
    let intent = ProfilePostPinSnapshot(
      target: try target(f),
      pin: pinning ? .none : .post(PostIdentity(postID: "synthetic-root")))
    let result = try await service.change(pinning, from: intent)
    #expect(result.pin == (pinning ? .post(intent.target.post) : .none))
    let sent = await transport.sent
    #expect(sent.map(\.httpMethod) == ["POST"])
    let bodyData = try #require(sent[0].httpBody)
    let decoded = try JSONSerialization.jsonObject(with: bodyData)
    let body = try #require(decoded as? [String: Any])
    #expect(Set(body.keys) == ["variables", "queryId"])
    #expect(body["variables"] as? [String: String] == ["tweet_id": "synthetic-root"])
  }
  @Test(arguments: [false, true])
  func anAlreadySatisfiedPinIntentSendsNothing(pinning: Bool) async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let transport = ScriptedTransport([])
    let service = try setup(f.service, transport).1
    let intent = ProfilePostPinSnapshot(
      target: try target(f),
      pin: pinning ? .post(PostIdentity(postID: "synthetic-root")) : .none)
    #expect(try await service.change(pinning, from: intent) == intent)
    #expect(await transport.sent.isEmpty)
  }
  @Test func pinRefreshReadsThePostAndTheProfileTogether() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let transport = ScriptedTransport(routing: [try detail(), try profile("another-post")])
    let snapshot = try await setup(f.service, transport).1.refresh(target(f))
    #expect(snapshot.pin == .post(PostIdentity(postID: "another-post")))
    #expect(await transport.sent.map(\.httpMethod) == ["GET", "GET"])
  }

  private func hiddenDirectory(_ ids: [String]) throws -> NetworkResponse {
    let entries: [[String: Any]] = ids.map { id in
      [
        "content": [
          "__typename": "TimelineTimelineItem",
          "itemContent": [
            "tweet_results": [
              "result": [
                "__typename": "Tweet", "rest_id": id,
                "core": ["user_results": ["result": ["rest_id": "another-author"]]],
                "legacy": [
                  "id_str": id, "user_id_str": "another-author",
                  "conversation_id_str": "synthetic-root",
                  "in_reply_to_status_id_str": "synthetic-root",
                ],
              ]
            ]
          ],
        ]
      ]
    }
    return try response(
      "XGQL-373",
      [
        "tweet": [
          "result": [
            "timeline_response": [
              "timeline": [
                "instructions": [["type": "TimelineAddEntries", "entries": entries]]
              ]
            ]
          ]
        ]
      ])
  }
  private func eligibility() throws -> [NetworkResponse] {
    [try detail(), try detail(author: "another-author", reply: true, postID: "synthetic-reply")]
  }
  @Test(arguments: [false, true])
  func hidingAndRestoringAreOneAcknowledgedWrite(hidden: Bool) async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let contract = hidden ? "RWEB-038" : "RWEB-039"
    let transport = ScriptedTransport([
      try response(contract, [hidden ? "tweet_moderate_put" : "tweet_unmoderate_put": "Done"])
    ])
    let service = try setup(f.service, transport).2
    let root = try target(f)
    let target = HiddenReplyTarget(
      owner: root.owner, root: root.post, reply: PostIdentity(postID: "synthetic-reply"))
    let result = try await service.change(
      hidden, from: HiddenReplySnapshot(target: target, state: hidden ? .visible : .hidden))
    #expect(result.state == (hidden ? .hidden : .visible))
    let sent = await transport.sent
    #expect(sent.map(\.httpMethod) == ["POST"])
    let data = try #require(sent[0].httpBody)
    let decoded = try JSONSerialization.jsonObject(with: data)
    let body = try #require(decoded as? [String: Any])
    #expect(Set(body.keys) == ["variables", "queryId"])
    #expect(body["variables"] as? [String: String] == ["tweetId": "synthetic-reply"])
  }
  @Test func aReplyBeyondTheFirstDirectoryPageCanStillBeHidden() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let transport = ScriptedTransport([
      try response("RWEB-038", ["tweet_moderate_put": "Done"])
    ])
    let service = try setup(f.service, transport).2
    let root = try target(f)
    let target = HiddenReplyTarget(
      owner: root.owner, root: root.post, reply: PostIdentity(postID: "synthetic-reply"))
    let result = try await service.change(
      true, from: HiddenReplySnapshot(target: target, state: .unknown))
    #expect(result.state == .hidden)
    #expect(await transport.sent.map(\.httpMethod) == ["POST"])
  }
  /// The root and the reply share one detail path; each answer follows the post it names.
  private func hiddenRefresh(
    root: NetworkResponse, reply: NetworkResponse, directory: NetworkResponse
  ) -> ScriptedTransport {
    ScriptedTransport { request, _ in
      let query = request.url?.query(percentEncoded: false) ?? ""
      if request.url?.path == directory.url.path { return directory }
      return query.contains("synthetic-reply") ? reply : root
    }
  }
  @Test(arguments: [
    "unknown", "wrong-author", "wrong-conversation", "already-hidden", "visible",
  ])
  func hiddenReplyRefreshReadsTogetherAndRejectsIneligibleReplies(_ scenario: String)
    async throws
  {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let transport = hiddenRefresh(
      root: try detail(),
      reply: try detail(
        author: scenario == "wrong-author" ? "100001" : "another-author",
        reply: true, postID: "synthetic-reply",
        conversation: scenario == "wrong-conversation" ? "another-root" : "synthetic-root"),
      directory: try hiddenDirectory(
        scenario == "unknown"
          ? ["other-reply"] : scenario == "already-hidden" ? ["synthetic-reply"] : []))
    let service = try setup(f.service, transport).2
    let root = try target(f)
    let target = HiddenReplyTarget(
      owner: root.owner, root: root.post, reply: PostIdentity(postID: "synthetic-reply"))
    if scenario.hasPrefix("wrong-") {
      await #expect(throws: (any Error).self) { try await service.refresh(target) }
    } else {
      let snapshot = try await service.refresh(target)
      let expected: HiddenReplyState =
        scenario == "unknown" ? .unknown : scenario == "already-hidden" ? .hidden : .visible
      #expect(snapshot.state == expected)
      if scenario == "already-hidden" {
        #expect(try await service.change(true, from: snapshot) == snapshot)
      }
    }
    let sent = await transport.sent
    #expect(sent.count == 3 && sent.allSatisfy { $0.httpMethod == "GET" })
  }
  @Test func reportingPreparesTheCanonicalAddressWithoutAnyRequest() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let preparation = LivePostReportPreparation()
    let page = try await preparation.prepare(target(f))
    #expect(page.target == (try target(f)))
    #expect(page.url.absoluteString.hasSuffix("/i/status/" + (try target(f)).post.postID))
    #expect(PostReportPage.allows(page.url, post: page.target.post))
  }
}

@MainActor struct OwnProfilePipelineTests {
  private struct Material: WebClientMaterialProviding {
    func material(for owner: AccountRef, profile: BrowserProfile) async throws -> WebClientMaterial
    {
      WebClientMaterial(
        bearer: "SYNTHETIC-WEB", sessionUserID: owner.id.userID,
        scriptURL: URL(string: "https://abs.twimg.com/responsive-web/client-web/main.0a.js")!)
    }
    func discard(_ account: AccountID) async {}
  }
  private struct Stamp: TransactionStamping {
    func header(method: String, url: URL, owner: AccountRef, profile: BrowserProfile) async throws
      -> String
    { "SYNTHETIC-STAMP" }
    func refresh(owner: AccountRef, profile: BrowserProfile) async throws {}
    func discard(_ account: AccountID) async {}
  }
  private func response(
    bio: String, identity: String = "100001", avatar: String = "", banner: String = ""
  ) throws -> NetworkResponse {
    let record = try #require(EndpointRegistry.bundled.reviewed(.xgql439Web2))
    let user: JSONValue = .object([
      "__typename": .string("User"), "rest_id": .string(identity),
      "core": .object(["name": .string("Profile"), "screen_name": .string("owner")]),
      "profile_bio": .object(["description": .string(bio)]),
      "location": .object(["location": .string("")]), "website": .object(["url": .string("")]),
      "avatar": .object(["image_url": .string(avatar)]),
      "banner": .object(["image_url": .string(banner)]),
      "legacy_extended_profile": .object([
        "birthdate": .object([
          "day": .integer(1), "month": .integer(2), "year": .integer(1990),
          "visibility": .string("self"), "year_visibility": .string("self"),
        ])
      ]),
    ])
    return NetworkResponse(
      url: try #require(record.baseURL), status: 200,
      body: try JSONEncoder().encode(
        JSONValue.object(["data": .object(["user": .object(["result": user])])])))
  }
  private func editor(
    _ f: Fixture, transport: ScriptedTransport, owner: AccountRef, root: URL,
    cache: TimelineFileCache? = nil,
    imageUploads: (any MediaUploadCommands)? = nil, bannerUploads: (any MediaUploadCommands)? = nil,
    removeBannerAvailable: Bool = false
  )
    async throws -> LiveOwnProfileEditor
  {
    let journal = ProfileEditJournal(root: try ApplicationSupportRoot.temporaryForTesting(root))
    try await journal.synchronize([owner])
    let store = TimelineStore()
    await store.synchronizeAccount(owner)
    let resolvedCache = try cache ?? TimelineFileCache(root: root)
    return LiveOwnProfileEditor(
      context: LiveRequestContext(
        service: f.service,
        pipeline: RequestPipeline(
          transport: transport, scheduler: try RequestScheduler()),
        webClient: Material(), transactions: Stamp()),
      journal: journal,
      store: store,
      cache: resolvedCache,
      imageUploads: imageUploads,
      imagesAvailable: imageUploads != nil,
      bannerUploads: bannerUploads,
      bannerAvailable: bannerUploads != nil,
      removeBannerAvailable: removeBannerAvailable
    )
  }
  @Test func oneSavePreservesMetadataAndIsConfirmedByItsAcknowledgement() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let write = try #require(EndpointRegistry.bundled.reviewed(.xRest02Web1))
    let ack = NetworkResponse(
      url: try #require(write.baseURL), status: 200, body: Data(#"{"id_str":"100001"}"#.utf8))
    let transport = ScriptedTransport([try response(bio: "Before"), ack])
    let source = try await editor(f, transport: transport, owner: owner, root: root)
    let baseline = try await source.read(username: "owner", owner: owner)
    var desired = baseline.fields
    desired.bio = "After"
    let result = try await source.save(desired, baseline: baseline)
    #expect(result.snapshot.fields == desired && result.snapshot.birthdate == baseline.birthdate)
    #expect(try await source.pending(owner: owner) == nil)
    // The editor's own read, then one write: no read before or after the save.
    let sent = await transport.sent
    #expect(sent.map(\.httpMethod) == ["GET", "POST"])
    let request = try #require(sent.first { $0.httpMethod == "POST" })
    let fields = try FormEncoder.decode(String(decoding: #require(request.httpBody), as: UTF8.self))
    #expect(fields.first { $0.name == "description" }?.value == "After")
    #expect(fields.first { $0.name == "birthdate_year" }?.value == "1990")
    #expect(request.value(forHTTPHeaderField: "x-client-transaction-id") == "SYNTHETIC-STAMP")
  }
  @Test func aForeignIdentityReadCannotStartAnEdit() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let transport = ScriptedTransport([try response(bio: "Other", identity: "100002")])
    let source = try await editor(f, transport: transport, owner: owner, root: root)
    await #expect(throws: (any Error).self) {
      try await source.read(username: "owner", owner: owner)
    }
    #expect(await transport.sent.allSatisfy { $0.httpMethod == "GET" })
    #expect(try await source.pending(owner: owner) == nil)
  }
  @Test func droppedWriteKeepsItsReceiptUntilExplicitReadAndNeverResends() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let transport = ScriptedTransport([try response(bio: "Before")])
    let initialCache = try TimelineFileCache(root: root)
    let source = try await editor(
      f, transport: transport, owner: owner, root: root, cache: initialCache)
    let baseline = try await source.read(username: "owner", owner: owner)
    var desired = baseline.fields
    desired.bio = "Wanted"
    await #expect(throws: ProfileEditingError.uncertain) {
      try await source.save(desired, baseline: baseline)
    }
    #expect(try await source.pending(owner: owner)?.fields == desired)
    await #expect(throws: ProfileEditingError.uncertain) {
      try await source.save(desired, baseline: baseline)
    }
    #expect(await transport.sent.filter { $0.httpMethod == "POST" }.count == 1)
    await initialCache.close()
    let recovery = ScriptedTransport([try response(bio: "Wanted")])
    let restarted = try await editor(f, transport: recovery, owner: owner, root: root)
    let fresh = try await restarted.useCurrent(username: "owner", owner: owner)
    let remaining = try await restarted.pending(owner: owner)
    #expect(fresh.fields == desired && remaining == nil)
    #expect(await recovery.sent.map(\.httpMethod) == ["GET"])
  }
  @Test(arguments: ["confirmed", "dropped", "wrong-owner"])
  func bannerRemovalIsConfirmedByItsAcknowledgementAndNeverReplays(_ scenario: String)
    async throws
  {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let record = try #require(EndpointRegistry.bundled.reviewed(.rweb042Web1))
    let url = try #require(record.baseURL)
    let image = "https://pbs.twimg.com/profile_banners/synthetic/1"
    var replies = [try response(bio: "Before", banner: image)]
    if scenario != "dropped" {
      replies.append(
        NetworkResponse(
          url: url, status: 200,
          body: try JSONEncoder().encode(
            JSONValue.object([
              "id_str": .string(scenario == "wrong-owner" ? "another-owner" : "100001")
            ]))))
    }
    let transport = ScriptedTransport(replies)
    let source = try await editor(
      f, transport: transport, owner: owner, root: root, removeBannerAvailable: true)
    let before = try await source.read(username: "owner", owner: owner)
    if scenario == "confirmed" {
      let result = try await source.saveImage(.removeBanner, baseline: before)
      #expect(result.snapshot.banner.isEmpty && result.snapshot.fields == before.fields)
      #expect(
        result.snapshot.birthdate == before.birthdate && result.snapshot.avatar == before.avatar)
      #expect(try await source.pending(owner: owner) == nil)
    } else {
      for _ in 0..<2 {
        await #expect(throws: ProfileEditingError.uncertain) {
          try await source.saveImage(.removeBanner, baseline: before)
        }
      }
      #expect(try await source.pending(owner: owner)?.action == .removeBanner)
    }
    let sent = await transport.sent
    #expect(sent.map(\.httpMethod) == ["GET", "POST"])
    let request = try #require(sent.first { $0.httpMethod == "POST" })
    let body = try FormEncoder.decode(String(decoding: #require(request.httpBody), as: UTF8.self))
    #expect(Set(body.map(\.name)) == Set(try record.variables().keys))
    #expect(
      body.count == 13 && !body.contains { $0.name == "media_id" || $0.name.hasPrefix("birthdate") }
    )
  }
  @Test(arguments: [ProfileImageSlot.avatar, .banner])
  func eachProfileImageUsesItsOwnUploadCategoryAndIsConfirmedByItsResponse(
    _ slot: ProfileImageSlot
  )
    async throws
  {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let uploadURL = URL(string: "https://upload.x.com/i/media/upload.json")!
    let uploadTransport = ScriptedTransport([
      NetworkResponse(
        url: uploadURL, status: 202, body: Data(#"{"media_id_string":"SYNTHETIC-MEDIA"}"#.utf8)),
      NetworkResponse(url: uploadURL, status: 204),
      NetworkResponse(
        url: uploadURL, status: 201, body: Data(#"{"media_id_string":"SYNTHETIC-MEDIA"}"#.utf8)),
    ])
    let uploads = LiveMediaUploadCommands(
      context: LiveRequestContext(
        service: f.service,
        pipeline: RequestPipeline(
          transport: uploadTransport, scheduler: try RequestScheduler()),
        challenges: ChallengeCoordinator(), webClient: Material()
      ),
      catalog: ReviewedProfileImageUploadCatalog(slot: slot)
    )
    let imageURL =
      slot == .avatar
      ? "https://pbs.twimg.com/profile_images/synthetic/new_normal.png"
      : "https://pbs.twimg.com/profile_banners/synthetic/1"
    let record = try #require(
      EndpointRegistry.bundled.reviewed(slot == .avatar ? .xRest03Web1 : .xRest04Web1)
    )
    let ack = NetworkResponse(
      url: try #require(record.baseURL), status: 200,
      body: try JSONSerialization.data(withJSONObject: [
        "id_str": "100001",
        slot == .avatar ? "profile_image_url_https" : "profile_banner_url": imageURL,
      ]))
    let transport = ScriptedTransport([try response(bio: "Before"), ack])
    let source = try await editor(
      f, transport: transport, owner: owner, root: root,
      imageUploads: slot == .avatar ? uploads : nil, bannerUploads: slot == .banner ? uploads : nil)
    let baseline = try await source.read(username: "owner", owner: owner)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let image = root.appendingPathComponent("private-capture.png")
    try SyntheticPhotoFixture.write(to: image, width: 300, height: 100, metadata: true)
    let original = try Data(contentsOf: image)
    let result = try await source.saveImage(.photo(slot: slot, file: image), baseline: baseline)
    #expect(
      result.snapshot.fields == baseline.fields && result.snapshot.birthdate == baseline.birthdate)
    #expect(
      slot == .avatar ? result.snapshot.avatar == imageURL : result.snapshot.banner == imageURL)
    #expect(try await source.pending(owner: owner) == nil)
    let uploaded = await uploadTransport.sent
    try #require(uploaded.count == 3)
    let body = try #require(uploaded[1].httpBody)
    let pngStart = try #require(body.range(of: Data([137, 80, 78, 71, 13, 10, 26, 10])))
    let imageBytes = body.subdata(in: pngStart.lowerBound..<body.endIndex)
    let decoded = try #require(CGImageSourceCreateWithData(imageBytes as CFData, nil))
    let properties =
      try #require(CGImageSourceCopyPropertiesAtIndex(decoded, 0, nil)) as NSDictionary
    #expect(properties[kCGImagePropertyGPSDictionary] == nil)
    #expect(
      (properties[kCGImagePropertyExifDictionary] as? NSDictionary)?[
        kCGImagePropertyExifDateTimeOriginal] == nil)
    #expect(try Data(contentsOf: image) == original)
    let initial = try #require(uploaded.first?.url)
    let query = URLComponents(url: initial, resolvingAgainstBaseURL: false)?.queryItems ?? []
    #expect(
      query.first { $0.name == "media_category" }?.value == (slot == .avatar ? nil : "banner_image")
    )
    #expect(query.first { $0.name == "media_type" }?.value == "image/png")
    #expect(await transport.sent.map(\.httpMethod) == ["GET", "POST"])
  }
  @Test func anUnfinishedProfileUploadSendsNoUpdateAndStaysRetryable() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let image = try #require(
      Bundle.module.url(
        forResource: "landscape", withExtension: "png", subdirectory: "Fixtures/ProfileEditing"))
    let uploads = ScriptedMedia(stuckCalls: [1, 2])
    let transport = ScriptedTransport([try response(bio: "Before")])
    let source = try await editor(
      f, transport: transport, owner: owner, root: root, imageUploads: uploads)
    let baseline = try await source.read(username: "owner", owner: owner)
    // An upload that never finished changed nothing on the profile: Save stays available and
    // no profile update is sent for it.
    for _ in 0..<2 {
      await #expect(throws: ProfileEditingError.unavailable) {
        try await source.saveImage(.photo(slot: .avatar, file: image), baseline: baseline)
      }
      #expect(try await source.pending(owner: owner) == nil)
    }
    #expect(await uploads.initialized == 2)
    #expect(await transport.sent.map(\.httpMethod) == ["GET"])
  }

}
