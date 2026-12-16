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

@MainActor struct SnoozeTopicSourceTests {
  private func response() throws -> NetworkResponse {
    let record = try #require(EndpointRegistry.bundled.reviewed(.rweb018Web1))
    return NetworkResponse(
      url: try #require(record.baseURL), status: 200,
      body: Data(
        #"{"data":{"viewer_v2":{"timeline_filters":[{"filter_type":"Topic","filters":[{"label":"Synthetic topic","icon_name":"synthetic_icon","value":"SYNTHETIC_TOPIC"}]}]}}}"#
          .utf8))
  }

  private func pipeline(_ transport: any HTTPTransport) throws -> RequestPipeline {
    let scheduler = try RequestScheduler()
    return RequestPipeline(transport: transport, scheduler: scheduler)
  }

  @Test
  func enabledCatalogReadUsesTheReviewedShapeAndReturnsServerChoices() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let transport = ScriptedTransport([try response()])
    let source = LiveSnoozeTopicSource(
      context: LiveRequestContext(
        service: f.service, pipeline: try pipeline(transport), webClient: StaticWebClientMaterial()),
      catalog: ReviewedSnoozeCatalog()
    )
    let topics = try await source.read(owner: owner)
    #expect(
      topics == [
        SnoozeTopic(id: "SYNTHETIC_TOPIC", label: "Synthetic topic", iconName: "synthetic_icon")
      ])
    let sent = await transport.sent
    let request = try #require(sent.first)
    #expect(sent.count == 1 && request.httpMethod == "GET" && request.httpBody == nil)
    let url = try #require(request.url)
    let query = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
    #expect(query == [URLQueryItem(name: "variables", value: "{}")])
    #expect(request.value(forHTTPHeaderField: "x-csrf-token") == "SYNTHETIC-CSRF")
    #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer SYNTHETIC-WEB")
    #expect(request.value(forHTTPHeaderField: "x-client-transaction-id") == nil)
  }

  private struct DriftedCatalog: SnoozeRequestCatalog {
    func profile(browser: BrowserProfile) -> SnoozeRequestProfile? {
      guard let profile = ReviewedSnoozeCatalog().profile(browser: browser) else { return nil }
      let original = profile.endpoint
      guard
        let endpoint = try? PipelineEndpoint(
          key: original.key, sourceDigest: "SYNTHETIC-UNREVIEWED-DIGEST",
          baseURL: original.baseURL, method: original.method, action: original.action,
          idempotent: original.idempotent, graphQL: original.graphQL,
          requiredRoots: original.requiredRoots, maximumBytes: original.maximumBytes,
          timeout: original.timeout, headers: original.headers, redirects: original.redirects,
          retry: original.retry,
          challenge: original.challenge)
      else { return nil }
      return SnoozeRequestProfile(
        endpoint: endpoint, payload: profile.payload, requestHeaders: profile.requestHeaders)
    }
  }

  @Test func unavailableCatalogAndDriftedReviewCannotDispatch() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let transport = ScriptedTransport([])
    let unavailable = LiveSnoozeTopicSource(
      context: LiveRequestContext(
        service: f.service, pipeline: try pipeline(transport), webClient: StaticWebClientMaterial()),
      catalog: nil
    )
    await #expect(throws: (any Error).self) { try await unavailable.read(owner: owner) }
    let drifted = LiveSnoozeTopicSource(
      context: LiveRequestContext(
        service: f.service, pipeline: try pipeline(transport), webClient: StaticWebClientMaterial()),
      catalog: DriftedCatalog()
    )
    await #expect(throws: RequestFailure.self) { try await drifted.read(owner: owner) }
    #expect(await transport.sent.isEmpty)
  }

  private actor HeldTransport: HTTPTransport {
    let gate: SaveGate
    let response: NetworkResponse
    init(gate: SaveGate, response: NetworkResponse) {
      self.gate = gate
      self.response = response
    }
    func send(_ request: URLRequest, maximumBytes: Int) async throws -> NetworkResponse {
      await gate.wait()
      return response
    }
  }

  @Test func accountSwitchRejectsALateCatalogResponse() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let gate = SaveGate()
    let transport = HeldTransport(gate: gate, response: try response())
    let source = LiveSnoozeTopicSource(
      context: LiveRequestContext(
        service: f.service, pipeline: try pipeline(transport), webClient: StaticWebClientMaterial()),
      catalog: ReviewedSnoozeCatalog()
    )
    let work = Task { try await source.read(owner: owner) }
    await gate.waitForEntry()
    try await f.signIn("100002")
    await gate.open()
    await #expect(throws: (any Error).self) { try await work.value }
  }

  @Test func cancelledCatalogReadDoesNotReportCommittedChoices() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let gate = SaveGate()
    let transport = HeldTransport(gate: gate, response: try response())
    let reports = Mutex<[SnoozeReadReport]>([])
    let source = LiveSnoozeTopicSource(
      context: LiveRequestContext(
        service: f.service, pipeline: try pipeline(transport), webClient: StaticWebClientMaterial(),
        report: { report in
          guard let report = report as? SnoozeReadReport else { return }
          reports.withLock { $0.append(report) }
        }),
      catalog: ReviewedSnoozeCatalog()
    )
    let work = Task { try await source.read(owner: owner) }
    await gate.waitForEntry()
    work.cancel()
    await gate.open()
    await #expect(throws: (any Error).self) { try await work.value }
    #expect(
      reports.withLock {
        !$0.isEmpty && $0.allSatisfy { $0.outcome != "committed" && $0.topicCount == nil }
      })
  }
}

@MainActor struct SnoozedHomeReadTests {
  private func response() throws -> NetworkResponse {
    let record = try #require(EndpointRegistry.bundled.reviewed(.xgql351Web2))
    return NetworkResponse(
      url: try #require(record.baseURL), status: 200,
      body: Data(
        #"{"data":{"home":{"home_timeline_urt":{"instructions":[{"type":"TimelineAddEntries","entries":[{"entryId":"cursor-bottom-1","sortIndex":"1","content":{"entryType":"TimelineTimelineCursor","__typename":"TimelineTimelineCursor","value":"synthetic-next","cursorType":"Bottom"}}]}]}}}}"#
          .utf8))
  }
  private func source(
    _ service: AccountService, transport: ScriptedTransport
  ) throws -> LiveTimelineDataSource {
    let scheduler = try RequestScheduler()
    let pipeline =
      RequestPipeline(transport: transport, scheduler: scheduler)
    return LiveTimelineDataSource(
      context: LiveRequestContext(
        service: service, pipeline: pipeline, challenges: ChallengeCoordinator(),
        webClient: StaticWebClientMaterial()),
      catalog: ReviewedTimelineCatalog()
    )
  }
  private func query(_ owner: AccountRef) -> QueryIdentity {
    QueryIdentity(
      account: owner.id, timeline: .home, sort: "ranked", excludedTopicIDs: ["SYNTHETIC-A"])
  }

  @Test
  func exclusionsSurviveFreshPageNextPageAndRefreshWithoutReadingTheTopicCatalog()
    async throws
  {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let transport = ScriptedTransport([try response(), try response(), try response()])
    let source = try source(f.service, transport: transport)
    let store = TimelineStore()
    let binding = try await store.bind(slotID: UUID(), query: query(owner), account: owner)
    for direction in [LoadDirection.refresh, .append, .refresh] {
      let ticket = try await store.begin(direction, binding: binding)
      try await store.commitFetched(ticket, from: source)
    }
    // Three pages, three requests: no snooze-topic read precedes any of them.
    let sent = await transport.sent
    #expect(sent.count == 3)
    for (index, request) in sent.enumerated() {
      let url = try #require(request.url)
      let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
      let encoded = try #require(components.queryItems?.first { $0.name == "variables" }?.value)
      let variables = try JSONDecoder().decode(JSONValue.self, from: Data(encoded.utf8))
      #expect(variables.at(["topicIds"]) == .array([.string("-SYNTHETIC-A")]))
      #expect(variables.at(["cursor"]) == (index == 1 ? .string("synthetic-next") : nil))
      #expect(request.httpMethod == "GET" && request.httpBody == nil)
      #expect(request.value(forHTTPHeaderField: "x-client-transaction-id") == nil)
    }
  }
}

@MainActor struct LiveTimelineTests {
  private let url = URL(string: "https://x.com/i/api/graphql/fixture/HomeTimeline")!
  private let page = Data(
    #"{"data":{"timeline_response":{"timeline":{"instructions":[{"__typename":"TimelineAddEntries","entries":[{"entry_id":"post-entry-1","sort_index":"90071992547409931234","content":{"__typename":"TimelineTimelineItem","content":{"__typename":"TimelineTweet","tweet_results":{"result":{"__typename":"Tweet","rest_id":"synthetic-post-1","details":{"full_text":"A synthetic post","created_at_ms":1700000000000},"core":{"user_results":{"result":{"__typename":"User","rest_id":"synthetic-user-1","core":{"name":"Synthetic author","screen_name":"reader"}}}}}}}}},{"entry_id":"bottom","sort_index":"0","content":{"__typename":"TimelineTimelineCursor","cursor_type":"Bottom","value":"opaque-next-cursor"}}]}]}}}}"#
      .utf8)

  private func profile() throws -> TimelineRequestProfile {
    let origins: Set<NetworkOrigin> = [try NetworkOrigin(url)]
    let endpoint = try PipelineEndpoint(
      key: EndpointKey(
        contractID: "XGQL-053", channel: .web, operationID: "fixture", path: nil,
        encoding: .getJSON, profileVersion: 1),
      sourceDigest: "fixture", baseURL: url, method: "GET", action: .read, idempotent: true,
      graphQL: true, requiredRoots: ["timeline_response"], maximumBytes: 64 * 1024,
      timeout: TimeoutProfile(name: "fixture", idleSeconds: 5, overall: .seconds(30)),
      headers: HeaderProfile.browser(
        BrowserProfile(userAgent: "SYNTHETIC-WebKit/1", acceptLanguage: "en", source: .runtime),
        origins: origins),
      redirects: RedirectPolicy(allowedOrigins: origins),
      retry: RetryPolicy(maximumAttempts: 1), challenge: .cloudflare)
    return TimelineRequestProfile(
      endpoint: endpoint,
      normalization: try NormalizationProfile(
        name: "fixture", version: 1, timelinePath: ["timeline_response", "timeline"],
        indexUnit: .utf16),
      bearer: .fixed("SYNTHETIC"), transactionIDs: false,
      payload: { request in
        var variables: [String: JSONValue] = ["count": .integer(20)]
        variables["cursor"] = request.cursor.map { .string($0.token) }
        return try GraphQLPayload(variables: variables)
      })
  }

  private func withTempCache(
    prefix: String,
    _ body: (TimelineFileCache) async throws -> Void
  ) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
      "\(prefix)-\(UUID().uuidString)")
    let cache = try TimelineFileCache(root: root)
    do {
      try await body(cache)
      await cache.close()
      try? FileManager.default.removeItem(at: root)
    } catch {
      await cache.close()
      try? FileManager.default.removeItem(at: root)
      throw error
    }
  }

  private func withReader(
    _ service: AccountService, transport: ScriptedTransport, catalog: any TimelineRequestCatalog,
    challenges: ChallengeCoordinator = ChallengeCoordinator(),
    transactions: (any TransactionStamping)? = nil,
    webClient: (any WebClientMaterialProviding)? = nil, report: ProbeReporter? = nil,
    _ body: (TimelineReader, TimelineStore) async throws -> Void
  ) async throws {
    let pipeline = try scriptedPipeline(transport)
    let store = TimelineStore()
    let source = LiveTimelineDataSource(
      context: LiveRequestContext(
        service: service, pipeline: pipeline, challenges: challenges, webClient: webClient,
        transactions: transactions, report: report),
      catalog: catalog
    )
    try await withTempCache(prefix: "roost-live") { cache in
      try await body(TimelineReader(store: store, cache: cache, source: source), store)
    }
  }

  @Test func transactionMaterialCookieRotationDoesNotInvalidateTheTimelineAttempt() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let base = try profile()
    let configured = TimelineRequestProfile(
      endpoint: base.endpoint, normalization: base.normalization, bearer: base.bearer,
      transactionIDs: true, payload: base.payload)
    let transactions = BrowserMaterialCache(
      generator: SyntheticTransactions(
        fetches: MaterialFetches(),
        prepare: { [service = f.service] account in
          let request = try await service.beginRequest(owner: account, scope: .background)
          try await service.commitCookies(
            [CookieRecord(name: "ct0", value: "SYNTHETIC-NEW-CSRF", domain: ".x.com")],
            from: URL(string: "https://x.com/home")!, request: request)
          await service.finishRequest(request)
        }))
    let transport = ScriptedTransport([NetworkResponse(url: url, status: 200, body: page)])
    try await withReader(
      f.service, transport: transport,
      catalog: SyntheticCatalog(profile: configured), transactions: transactions
    ) { reader, store in
      await reader.synchronizeAccount(owner)
      let binding = try await reader.open(
        slotID: UUID(),
        query: QueryIdentity(account: owner.id, timeline: .home), account: owner)
      #expect(try await reader.load(.refresh, binding: binding))
      #expect(try await store.snapshot(binding).posts.count == 1)
    }
    let requests = await transport.sent
    #expect(requests.count == 1)
    #expect(requests.first?.value(forHTTPHeaderField: "x-csrf-token") == "SYNTHETIC-NEW-CSRF")
    #expect(
      requests.first?.value(forHTTPHeaderField: "x-client-transaction-id") == "SYNTHETIC-m1-GET")
  }

  @Test func liveReadsCommitThroughTheReaderAndPageWithTheReturnedCursor() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let transport = ScriptedTransport([
      NetworkResponse(url: url, status: 200, body: page),
      NetworkResponse(url: url, status: 200, body: page),
    ])
    try await withReader(
      f.service, transport: transport, catalog: SyntheticCatalog(profile: profile())
    ) { reader, store in
      await reader.synchronizeAccount(owner)
      let binding = try await reader.open(
        slotID: UUID(), query: QueryIdentity(account: owner.id, timeline: .home, sort: "ranked"),
        account: owner)
      #expect(try await reader.load(.refresh, binding: binding))
      let first = try await store.snapshot(binding)
      #expect(first.posts.keys.contains(PostIdentity(postID: "synthetic-post-1")))
      #expect(first.state.cursors[.bottom] == TimelineCursor(token: "opaque-next-cursor"))
      _ = try await reader.load(.append, binding: binding)
    }
    let sent = await transport.sent
    #expect(sent.count == 2)
    let firstQuery = try #require(sent.first?.url?.query(percentEncoded: false))
    let secondQuery = try #require(sent.last?.url?.query(percentEncoded: false))
    #expect(!firstQuery.contains("opaque-next-cursor"))
    #expect(secondQuery.contains(#""cursor":"opaque-next-cursor""#))
    #expect(sent.first?.value(forHTTPHeaderField: "x-csrf-token") == "SYNTHETIC-CSRF")
    #expect(sent.first?.value(forHTTPHeaderField: "x-client-transaction-id") == nil)
  }

  @Test func challengedLiveReadWaitsForTheBridgeAndRetriesOnce() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let transport = ScriptedTransport([
      NetworkResponse(url: url, status: 403, headers: ["cf-mitigated": "challenge"]),
      NetworkResponse(url: url, status: 200, body: page),
    ])
    let challenges = ChallengeCoordinator()
    try await withReader(
      f.service, transport: transport, catalog: SyntheticCatalog(profile: profile()),
      challenges: challenges
    ) { reader, store in
      await reader.synchronizeAccount(owner)
      let binding = try await reader.open(
        slotID: UUID(), query: QueryIdentity(account: owner.id, timeline: .home), account: owner)
      let load = Task { try await reader.load(.refresh, binding: binding) }
      var presentation: ChallengePresentation?
      for await pending in await challenges.presentations() where !pending.isEmpty {
        presentation = pending.first
        break
      }
      #expect(await transport.sent.count == 1)
      await challenges.complete(try #require(presentation).id)
      #expect(try await load.value)
      #expect(await transport.sent.count == 2)
      #expect(
        try await store.snapshot(binding).posts.keys.contains(
          PostIdentity(postID: "synthetic-post-1")))
    }
  }

  @Test func test_SESSION_02_corruptAccountSendsNothingWhileHealthyAccountReads() async throws {
    let f = try await Fixture.make()
    let broken = try await f.signIn("100001")
    try await f.signIn("100002")
    let key = SecretKey(
      account: AccountID(userID: "100001"), audience: .xWeb, mode: .cookie,
      contextID: broken.contextID)
    let old = await f.secrets.read(key)
    try await f.secrets.replace(key, expected: old, value: Data("corrupt".utf8))
    let restarted = try await f.restart()
    let accounts = try #require(restarted.current?.accounts)
    let corrupt = try #require(accounts.first { $0.id.userID == "100001" })
    let healthy = try #require(accounts.first { $0.id.userID == "100002" })
    #expect(corrupt.status == .recoverableInvalidSession)
    for scope in [RequestScope.page, .background] {
      await #expect(throws: (any Error).self) {
        try await restarted.beginRequest(owner: corrupt.reference, scope: scope)
      }
    }
    let transport = ScriptedTransport([NetworkResponse(url: url, status: 200, body: page)])
    try await withReader(
      restarted, transport: transport, catalog: SyntheticCatalog(profile: profile())
    ) { reader, _ in
      await reader.synchronizeAccount(healthy.reference)
      let binding = try await reader.open(
        slotID: UUID(), query: QueryIdentity(account: healthy.id, timeline: .home),
        account: healthy.reference)
      #expect(try await reader.load(.refresh, binding: binding))
    }
    let sent = await transport.sent
    #expect(sent.count == 1)
    #expect(sent.first?.value(forHTTPHeaderField: "Cookie")?.contains("twid=u%3D100002") == true)
  }

  @Test func pinnedRefreshesReplaceTheWholeSetInServerOrder() async throws {
    struct PinnedCatalog: TimelineRequestCatalog {
      let profile: TimelineRequestProfile
      func profile(for query: QueryIdentity, browser: BrowserProfile) -> TimelineRequestProfile? {
        query.timeline == .pinned ? profile : nil
      }
    }
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let base = try profile().endpoint
    let endpoint = try PipelineEndpoint(
      key: base.key, sourceDigest: base.sourceDigest, baseURL: base.baseURL, method: base.method,
      action: base.action, idempotent: true, graphQL: true, requiredRoots: ["pinned_timelines"],
      maximumBytes: base.maximumBytes, timeout: base.timeout, headers: base.headers,
      redirects: base.redirects, retry: base.retry)
    let pinned = TimelineRequestProfile(
      endpoint: endpoint,
      normalization: try NormalizationProfile(
        name: "pinned", version: 1, timelinePath: ["pinned_timelines"], indexUnit: .utf16),
      shape: .pinnedTimelines, bearer: .fixed("SYNTHETIC"), transactionIDs: false,
      payload: { _ in try GraphQLPayload(variables: [String: JSONValue]()) })
    let two = Data(
      #"{"data":{"pinned_timelines":{"pinned_timelines":[{"__typename":"ListPinnedTimeline","list":{"rest_id":"1","name":"Reading"}},{"__typename":"CommunityPinnedTimeline","community_results":{"result":{"rest_id":"9","name":"Makers"}}}]}}}"#
        .utf8)
    let one = Data(
      #"{"data":{"pinned_timelines":{"pinned_timelines":[{"__typename":"CommunityPinnedTimeline","community_results":{"result":{"rest_id":"9","name":"Makers"}}}]}}}"#
        .utf8)
    let transport = ScriptedTransport([
      NetworkResponse(url: url, status: 200, body: two),
      NetworkResponse(url: url, status: 200, body: one),
    ])
    try await withReader(
      f.service, transport: transport, catalog: PinnedCatalog(profile: pinned)
    ) { reader, store in
      await reader.synchronizeAccount(owner)
      let binding = try await reader.open(
        slotID: UUID(), query: QueryIdentity(account: owner.id, timeline: .pinned), account: owner)
      _ = try await reader.load(.refresh, binding: binding)
      #expect(
        try await store.snapshot(binding).state.entries.map(\.id.entryID) == [
          "list-1", "community-9",
        ])
      _ = try await reader.load(.refresh, binding: binding)
      #expect(
        try await store.snapshot(binding).state.entries.map(\.id.entryID) == ["community-9"])
    }
  }

  /// The reviewed catalog builds the ranked home request only from its record: the observed
  /// URL, fixed headers, reviewed variables with the cursor added, features and field toggles,
  /// and the runtime web client token; no transaction ID. The home page it reads the token from
  /// never reaches this transport.
  @Test func reviewedHomeRequestIsBuiltFromItsRecord() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let record = try #require(
      EndpointRegistry.bundled.reviewed.first { $0.contractID == "XGQL-351" })
    let url = try #require(record.baseURL)
    let home = Data(
      #"{"data":{"home":{"home_timeline_urt":{"instructions":[{"type":"TimelineAddEntries","entries":[{"entryId":"cursor-bottom-1","sortIndex":"1","content":{"entryType":"TimelineTimelineCursor","__typename":"TimelineTimelineCursor","value":"opaque-next","cursorType":"Bottom"}}]}]}}}}"#
        .utf8)
    let transport = ScriptedTransport([
      NetworkResponse(url: url, status: 200, body: home),
      NetworkResponse(url: url, status: 200, body: home),
    ])
    let reports = Mutex<[TimelineReadReport]>([])
    let report: ProbeReporter = { report in
      guard let report = report as? TimelineReadReport else { return }
      reports.withLock { $0.append(report) }
    }
    try await withReader(
      f.service, transport: transport, catalog: ReviewedTimelineCatalog(),
      webClient: StaticWebClientMaterial(), report: report
    ) { reader, _ in
      await reader.synchronizeAccount(owner)
      let binding = try await reader.open(
        slotID: UUID(), query: QueryIdentity(account: owner.id, timeline: .home, sort: "ranked"),
        account: owner)
      #expect(try await reader.load(.refresh, binding: binding))
      _ = try await reader.load(.append, binding: binding)
      let sent = await transport.sent
      #expect(sent.count == 2)
      let first = try #require(sent.first)
      #expect(first.url?.path() == url.path())
      #expect(first.value(forHTTPHeaderField: "Authorization") == "Bearer SYNTHETIC-WEB")
      #expect(first.value(forHTTPHeaderField: "Content-Type") == "application/json")
      #expect(first.value(forHTTPHeaderField: "x-twitter-active-user") == "yes")
      #expect(first.value(forHTTPHeaderField: "x-twitter-auth-type") == "OAuth2Session")
      #expect(first.value(forHTTPHeaderField: "x-csrf-token") == "SYNTHETIC-CSRF")
      #expect(first.value(forHTTPHeaderField: "x-client-transaction-id") == nil)
      func items(_ request: URLRequest) -> [URLQueryItem] {
        request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems }
          ?? []
      }
      func parameter(_ request: URLRequest, _ name: String) throws -> JSONValue {
        let text = items(request).first { $0.name == name }?.value ?? ""
        return try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
      }
      #expect(Set(items(first).map(\.name)) == ["variables", "features", "fieldToggles"])
      #expect(try parameter(first, "variables") == .object(try record.variables()))
      #expect(try parameter(first, "features") == .object(try #require(record.features)))
      #expect(try parameter(first, "fieldToggles") == .object(try #require(record.fieldToggles)))
      let next = try parameter(try #require(sent.last), "variables")
      #expect(next.at(["cursor"]) == .string("opaque-next"))
      #expect(next.at(["count"]) == .integer(20))
      #expect(reports.withLock { $0.map(\.outcome) } == ["committed", "committed"])
      #expect(reports.withLock { $0.map(\.httpStatus) } == [200, 200])
      #expect(reports.withLock { $0.first?.contractID } == "XGQL-351")
      #expect(reports.withLock { $0.first?.cursors } == ["bottom"])
      // Reports name cursor kinds only; module positions would carry entry IDs.
      #expect(LiveTimelineDataSource.category(.showMore("conversationthread-1")) == "showMore")

      // Bookmarks have no reviewed record: nothing is sent.
      let bookmarks = try await reader.open(
        slotID: UUID(), query: QueryIdentity(account: owner.id, timeline: .bookmarks),
        account: owner)
      await #expect(throws: TimelineReadError.self) {
        try await reader.load(.refresh, binding: bookmarks)
      }
      #expect(await transport.sent.count == 2)
    }
  }

  /// A post page asks for its conversation thread with the focal post ID added to the reviewed
  /// TweetDetail variables; the thread's replies commit under the post's query.
  @Test func reviewedPostThreadRequestCarriesTheFocalPost() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let record = try #require(
      EndpointRegistry.bundled.reviewed.first { $0.contractID == "XGQL-440" })
    let url = try #require(record.baseURL)
    let thread = Data(
      #"{"data":{"threaded_conversation_with_injections_v2":{"instructions":[{"type":"TimelineAddEntries","entries":[{"entryId":"tweet-900001","sortIndex":"2","content":{"entryType":"TimelineTimelineItem","__typename":"TimelineTimelineItem","itemContent":{"itemType":"TimelineTweet","__typename":"TimelineTweet","tweet_results":{"result":{"__typename":"Tweet","rest_id":"900001","core":{"user_results":{"result":{"__typename":"User","rest_id":"1","core":{"name":"Synthetic","screen_name":"synthetic"}}}},"legacy":{"full_text":"Focal","created_at":"Wed Oct 10 20:19:24 +0000 2018"}}}}}}]}]}}}"#
        .utf8)
    let transport = ScriptedTransport([NetworkResponse(url: url, status: 200, body: thread)])
    try await withReader(
      f.service, transport: transport, catalog: ReviewedTimelineCatalog(),
      webClient: StaticWebClientMaterial(namesSessionUser: false)
    ) { reader, store in
      await reader.synchronizeAccount(owner)
      let binding = try await reader.open(
        slotID: UUID(), query: QueryIdentity(account: owner.id, timeline: .post, owner: "900001"),
        account: owner)
      #expect(try await reader.load(.refresh, binding: binding))
      let sent = try #require(await transport.sent.first)
      #expect(sent.url?.path() == url.path())
      let sentURL = try #require(sent.url)
      let text = try #require(
        URLComponents(url: sentURL, resolvingAgainstBaseURL: false)?.queryItems?
          .first { $0.name == "variables" }?.value)
      let variables = try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
      #expect(variables.at(["focalTweetId"]) == .string("900001"))
      #expect(variables.at(["rankingMode"]) == .string("Relevance"))
      #expect(
        try await store.snapshot(binding).posts.keys.contains(PostIdentity(postID: "900001")))
    }
  }

  /// Each reviewed timeline builds its request from its own record: the lists page, a list, a
  /// community in both sorts (only the two observed ranking modes), the Following home timeline
  /// as a POST object body with the operation ID as queryId, and the pinned set.
  @Test func reviewedTimelinesAddOnlyTheirDeclaredValues() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let empty = Data(#"{"data":{}}"#.utf8)
    let url = try #require(URL(string: "https://x.com/"))
    let transport = ScriptedTransport(
      Array(repeating: NetworkResponse(url: url, status: 200, body: empty), count: 6))
    let queries = [
      QueryIdentity(account: owner.id, timeline: .lists),
      QueryIdentity(account: owner.id, timeline: .list, owner: "700001"),
      QueryIdentity(account: owner.id, timeline: .community, owner: "800001", sort: "top"),
      QueryIdentity(account: owner.id, timeline: .community, owner: "800001", sort: "latest"),
      QueryIdentity(account: owner.id, timeline: .home, sort: "latest"),
      QueryIdentity(account: owner.id, timeline: .pinned),
    ]
    try await withReader(
      f.service, transport: transport, catalog: ReviewedTimelineCatalog(),
      webClient: StaticWebClientMaterial(namesSessionUser: false)
    ) { reader, _ in
      await reader.synchronizeAccount(owner)
      for query in queries {
        let binding = try await reader.open(slotID: UUID(), query: query, account: owner)
        _ = try? await reader.load(.refresh, binding: binding)
      }
    }
    let sent = await transport.sent
    #expect(sent.count == queries.count)
    func variables(_ request: URLRequest) throws -> JSONValue {
      if let body = request.httpBody {
        return try JSONDecoder().decode(JSONValue.self, from: body).at(["variables"]) ?? .null
      }
      let text =
        request.url.flatMap {
          URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems?
            .first { $0.name == "variables" }?.value
        } ?? "null"
      return try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
    }
    let names = sent.map { $0.url?.lastPathComponent }
    #expect(
      names == [
        "ListsManagementPageTimeline", "ListLatestTweetsTimeline", "CommunityTweetsTimeline",
        "CommunityTweetsTimeline", "HomeLatestTimeline", "PinnedTimelines",
      ])
    #expect(try variables(sent[0]) == .object(["count": .integer(100)]))
    #expect(try variables(sent[1]).at(["listId"]) == .string("700001"))
    #expect(try variables(sent[2]).at(["rankingMode"]) == .string("Relevance"))
    #expect(try variables(sent[3]).at(["rankingMode"]) == .string("Recency"))
    #expect(try variables(sent[3]).at(["communityId"]) == .string("800001"))
    let following = sent[4]
    #expect(following.httpMethod == "POST")
    #expect(following.value(forHTTPHeaderField: "Content-Type") == "application/json")
    let body = try JSONDecoder().decode(JSONValue.self, from: try #require(following.httpBody))
    #expect(body.at(["queryId"])?.stringValue == following.url?.pathComponents.dropLast().last)
    #expect(body.at(["variables", "enableRanking"]) == .bool(false))
    #expect(body.at(["variables", "seenTweetIds"]) == nil)
    #expect(try variables(sent[5]) == .object([:]))
    // A sort without an observed ranking mode has no request description.
    let record = try #require(
      EndpointRegistry.bundled.reviewed.first { $0.contractID == "RWEB-004" })
    #expect(throws: ReviewedEndpointError.disallowedValue) {
      try record.variables(adding: ["rankingMode": .string("Likes")])
    }
    #expect(
      ReviewedTimelineCatalog().profile(
        for: QueryIdentity(account: owner.id, timeline: .community, owner: "1", sort: "media"),
        browser: try #require(f.service.browserProfile(for: owner))) == nil)
  }

  @Test func excludedTopicsCannotSilentlyUseAnUnfilteredProfile() throws {
    let catalog = ReviewedTimelineCatalog()
    let browser = try BrowserProfile(
      userAgent: "SYNTHETIC-WebKit/1", acceptLanguage: "en", source: .runtime)
    let account = AccountID(userID: "SYNTHETIC")
    for (timeline, sort) in [(TimelineKind.user, "latest"), (.home, "latest"), (.list, "latest")] {
      let query = QueryIdentity(
        account: account, timeline: timeline, owner: "SYNTHETIC", sort: sort,
        excludedTopicIDs: ["SYNTHETIC-TOPIC"])
      #expect(catalog.profile(for: query, browser: browser) == nil)
    }
    let excluded = QueryIdentity(
      account: account, timeline: .home, sort: "ranked",
      excludedTopicIDs: ["opaque=+/%", "0009007199254740993"])
    let profile = try #require(catalog.profile(for: excluded, browser: browser))
    let reviewed = try #require(EndpointRegistry.bundled.reviewed(.xgql351Web2))
    #expect(
      profile.endpoint.key == reviewed.key && profile.endpoint.sourceDigest == reviewed.digest)
    #expect(
      profile.endpoint.redirects.maximumHops == 0 && profile.endpoint.retry.maximumAttempts == 2)
    let refresh = try profile.payload(
      TimelinePageRequest(
        query: excluded, direction: .refresh, cursor: TimelineCursor(token: "old-top")))
    #expect(refresh.variables["cursor"] == nil)
    #expect(
      refresh.variables["topicIds"]
        == .array([.string("-0009007199254740993"), .string("-opaque=+/%")]))
    #expect(refresh.features == reviewed.features && refresh.fieldToggles == reviewed.fieldToggles)
    let append = try profile.payload(
      TimelinePageRequest(
        query: excluded, direction: .append, cursor: TimelineCursor(token: "opaque-next")))
    #expect(append.variables["topicIds"] == refresh.variables["topicIds"])
    #expect(append.variables["cursor"] == .string("opaque-next"))
    let unfiltered = QueryIdentity(account: account, timeline: .home, sort: "ranked")
    #expect(throws: TimelineReadError.self) {
      try profile.payload(TimelinePageRequest(query: unfiltered, direction: .refresh, cursor: nil))
    }
    #expect(throws: TimelineReadError.self) {
      try profile.payload(TimelinePageRequest(query: excluded, direction: .append, cursor: nil))
    }
    #expect(throws: TimelineReadError.self) {
      try profile.payload(
        TimelinePageRequest(
          query: excluded, direction: .prepend, cursor: TimelineCursor(token: "top")))
    }
  }

  @Test(arguments: [TimelineKind.user, .home, .list])
  func topicExclusionsCannotEscapeThroughOtherTimelinePaths(timeline: TimelineKind) async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let transport = ScriptedTransport([NetworkResponse(url: url, status: 200, body: page)])
    try await withReader(
      f.service, transport: transport, catalog: SyntheticCatalog(profile: profile())
    ) { reader, _ in
      await reader.synchronizeAccount(owner)
      let binding = try await reader.open(
        slotID: UUID(),
        query: QueryIdentity(
          account: owner.id, timeline: timeline, owner: "SYNTHETIC", sort: "latest",
          excludedTopicIDs: ["SYNTHETIC-TOPIC"]), account: owner)
      await #expect(throws: TimelineReadError.self) {
        try await reader.load(.refresh, binding: binding)
      }
    }
    #expect(await transport.sent.isEmpty)
  }

  @Test func replySortUsesOnlyObservedModesAndKeepsRefreshAndPaginationIndependent() throws {
    let catalog = ReviewedTimelineCatalog()
    let browser = try BrowserProfile(
      userAgent: "SYNTHETIC-WebKit/1", acceptLanguage: "en", source: .runtime)
    let account = AccountID(userID: "SYNTHETIC")
    let record = try #require(EndpointRegistry.bundled.reviewed(.xgql440Web2))
    for sort in [ReplySort.recent, .likes] {
      let query = QueryIdentity(
        account: account, timeline: .post, owner: "SYNTHETIC-POST", sort: sort.queryValue)
      let profile = try #require(catalog.profile(for: query, browser: browser))
      #expect(profile.endpoint.key == record.key && profile.endpoint.sourceDigest == record.digest)
      #expect(profile.transactionIDs && profile.acceptsCursor)
      // A reviewed GET read retries one transient transport failure.
      #expect(profile.endpoint.retry.maximumAttempts == 2)
      let refresh = try profile.payload(
        TimelinePageRequest(
          query: query, direction: .refresh, cursor: TimelineCursor(token: "old-top")))
      #expect(refresh.variables["rankingMode"] == .string(sort.rankingMode))
      #expect(refresh.variables["referrer"] == .string("tweet"))
      #expect(refresh.variables["focalTweetId"] == .string("SYNTHETIC-POST"))
      #expect(refresh.variables["cursor"] == nil)
      // Both maps are sent; equality alone would also hold if neither were.
      #expect(refresh.features != nil && refresh.fieldToggles != nil)
      #expect(refresh.features == record.features && refresh.fieldToggles == record.fieldToggles)
      let append = try profile.payload(
        TimelinePageRequest(
          query: query, direction: .append, cursor: TimelineCursor(token: "opaque+/cursor==")))
      #expect(append.variables["cursor"] == .string("opaque+/cursor=="))
      #expect(append.variables["rankingMode"] == refresh.variables["rankingMode"])
      #expect(throws: TimelineReadError.self) {
        try profile.payload(TimelinePageRequest(query: query, direction: .append, cursor: nil))
      }
      #expect(throws: TimelineReadError.self) {
        try profile.payload(
          TimelinePageRequest(
            query: query, direction: .prepend, cursor: TimelineCursor(token: "top")))
      }
      let other = QueryIdentity(
        account: account, timeline: .post, owner: "SYNTHETIC-POST",
        sort: sort == .recent ? ReplySort.likes.queryValue : ReplySort.recent.queryValue)
      #expect(throws: TimelineReadError.self) {
        try profile.payload(TimelinePageRequest(query: other, direction: .refresh, cursor: nil))
      }
    }
    let confirmation = QueryIdentity(
      account: account, timeline: .post, owner: "SYNTHETIC-POST")
    let legacy = try #require(catalog.profile(for: confirmation, browser: browser))
    #expect(legacy.endpoint.key == EndpointRegistry.bundled.reviewed(.xgql440Web1)?.key)
    #expect(
      try legacy.payload(TimelinePageRequest(query: confirmation, direction: .refresh, cursor: nil))
        .variables["rankingMode"] == .string("Relevance"))
    #expect(ReplySort.relevance.queryValue == "latest")
    #expect(
      catalog.profile(
        for: QueryIdentity(account: account, timeline: .post, owner: "SYNTHETIC", sort: "unknown"),
        browser: browser) == nil)
    #expect(throws: ReviewedEndpointError.self) {
      try record.variables(adding: [
        "focalTweetId": .string("SYNTHETIC"), "rankingMode": .string("Relevance"),
      ])
    }
  }

  @Test func reviewedSearchUsesObservedProductsAndPreservesTheQueryAndCursor() throws {
    let catalog = ReviewedTimelineCatalog()
    let browser = try BrowserProfile(
      userAgent: "SYNTHETIC-WebKit/1", acceptLanguage: "en", source: .runtime)
    let account = AccountID(userID: "100001")
    for (filter, product, translatedBio) in [
      (nil as String?, "Top", true), ("live", "Latest", false), ("user", "People", true),
      ("image", "Media", false), ("video", "Media", false),
    ] {
      let query = QueryIdentity(
        account: account, timeline: .search, child: filter, filter: "SwiftUI \"日本語\" & 🐦")
      let profile = try #require(catalog.profile(for: query, browser: browser))
      #expect(profile.endpoint.key.contractID == "XGQL-398")
      #expect(profile.transactionIDs)
      let payload = try profile.payload(
        TimelinePageRequest(
          query: query, direction: .append,
          cursor: TimelineCursor(token: "opaque+/cursor==")))
      let expected =
        filter == "image"
        ? "(\(query.filter)) filter:images"
        : filter == "video" ? "(\(query.filter)) filter:videos" : query.filter
      #expect(payload.variables["rawQuery"] == .string(expected))
      #expect(payload.variables["product"] == .string(product))
      #expect(payload.variables["withGrokTranslatedBio"] == .bool(translatedBio))
      #expect(payload.variables["cursor"] == .string("opaque+/cursor=="))
      #expect(payload.variables["count"] == .integer(20))
    }
    for filter in ["unknown", "media-unreviewed", "lists"] {
      #expect(
        catalog.profile(
          for: QueryIdentity(
            account: account, timeline: .search, child: filter, filter: "SwiftUI"),
          browser: browser) == nil)
    }
    #expect(
      catalog.profile(
        for: QueryIdentity(account: account, timeline: .search, filter: " \n"), browser: browser)
        == nil)
  }

  private struct DriftedCatalog: TimelineRequestCatalog {
    func profile(for query: QueryIdentity, browser: BrowserProfile) -> TimelineRequestProfile? {
      guard let profile = ReviewedTimelineCatalog().profile(for: query, browser: browser) else {
        return nil
      }
      let original = profile.endpoint
      guard
        let endpoint = try? PipelineEndpoint(
          key: original.key, sourceDigest: "SYNTHETIC-UNREVIEWED-DIGEST",
          baseURL: original.baseURL, method: original.method, action: original.action,
          idempotent: original.idempotent, graphQL: original.graphQL,
          requiredRoots: original.requiredRoots, maximumBytes: original.maximumBytes,
          timeout: original.timeout, headers: original.headers, redirects: original.redirects,
          retry: original.retry,
          challenge: original.challenge)
      else { return nil }
      return TimelineRequestProfile(
        endpoint: endpoint, normalization: profile.normalization, shape: profile.shape,
        bearer: profile.bearer, transactionIDs: profile.transactionIDs,
        requestHeaders: profile.requestHeaders, acceptsCursor: profile.acceptsCursor,
        payload: profile.payload)
    }
  }

  enum RefusedProfile: CaseIterable, Sendable { case unreviewedContract, driftedDigest }

  /// A request the production gate refuses is not prepared at all: no web client material is
  /// read and nothing reaches the transport. The profile either names a snapshot contract with
  /// no reviewed record, or a reviewed contract whose endpoint digest drifted from the record.
  @Test(arguments: RefusedProfile.allCases)
  func refusedRequestsPrepareNothing(_ refused: RefusedProfile) async throws {
    actor Counting: WebClientMaterialProviding {
      private(set) var reads = 0
      func material(for owner: AccountRef, profile: BrowserProfile) async throws
        -> WebClientMaterial
      {
        reads += 1
        throw WebClientMaterialError.unavailable
      }
      func discard(_ account: AccountID) async {}
    }
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let base = try profile()
    let unreviewed = TimelineRequestProfile(
      endpoint: base.endpoint, normalization: base.normalization, bearer: .webClient,
      transactionIDs: false, payload: base.payload)
    let catalog: any TimelineRequestCatalog =
      switch refused {
      case .unreviewedContract: SyntheticCatalog(profile: unreviewed)
      case .driftedDigest: DriftedCatalog()
      }
    let query = QueryIdentity(account: owner.id, timeline: .home)
    // The refusal must come from the request gate, not from a missing profile.
    #expect(
      catalog.profile(
        for: query, browser: try #require(f.service.browserProfile(for: owner))) != nil)
    let transport = ScriptedTransport([])
    let clock = MonotonicRequestClock()
    let material = Counting()
    let source = LiveTimelineDataSource(
      context: LiveRequestContext(
        service: f.service,
        pipeline: RequestPipeline(
          transport: transport,
          scheduler: try RequestScheduler(maximumRequests: 100, maximumPerOrigin: 20, clock: clock),
          clock: clock),
        challenges: ChallengeCoordinator(), webClient: material),
      catalog: catalog
    )
    let store = TimelineStore()
    try await withTempCache(prefix: "roost-refused") { cache in
      let reader = TimelineReader(store: store, cache: cache, source: source)
      await reader.synchronizeAccount(owner)
      let binding = try await reader.open(
        slotID: UUID(), query: query, account: owner)
      await #expect(throws: TimelineReadError.self) {
        try await reader.load(.refresh, binding: binding)
      }
      #expect(try await store.snapshot(binding).state.loads[.refresh] == .failed(.unavailable))
    }
    #expect(await material.reads == 0)
    #expect(await transport.sent.isEmpty)
  }

  @Test func unreviewedQueriesAndReplacedSessionsNeverReachTransport() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let transport = ScriptedTransport([NetworkResponse(url: url, status: 200, body: page)])
    try await withReader(
      f.service, transport: transport, catalog: ReviewedTimelineCatalog()
    ) { reader, store in
      await reader.synchronizeAccount(owner)
      let home = try await reader.open(
        slotID: UUID(), query: QueryIdentity(account: owner.id, timeline: .home), account: owner)
      await #expect(throws: TimelineReadError.self) {
        try await reader.load(.refresh, binding: home)
      }
      #expect(try await store.snapshot(home).state.loads[.refresh] == .failed(.unavailable))
    }

    try await withReader(
      f.service, transport: transport, catalog: SyntheticCatalog(profile: profile())
    ) { liveReader, _ in
      await liveReader.synchronizeAccount(owner)
      let stale = try await liveReader.open(
        slotID: UUID(), query: QueryIdentity(account: owner.id, timeline: .home), account: owner)
      try await f.signIn("100002")
      await #expect(throws: (any Error).self) {
        try await liveReader.load(.refresh, binding: stale)
      }
    }
    #expect(await transport.sent.isEmpty)
  }

  @Test(arguments: [HomeTimelineSort.latest, .ranked])
  func showLatestHomeRefreshOmitsTopCursorAndPreservesPostsOnCursorOnlyResponse(
    sort: HomeTimelineSort
  ) async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let endpointID: EndpointID = sort == .latest ? .rweb001Web1 : .xgql351Web1
    let record = try #require(EndpointRegistry.bundled.reviewed(endpointID))
    let endpointURL = try #require(record.baseURL)

    func homePage(posts: [(id: String, sort: String)], top: String, bottom: String) -> Data {
      var entries: [String] = posts.map { post in
        """
        {"entryId":"tweet-\(post.id)","sortIndex":"\(post.sort)","content":{"entryType":"TimelineTimelineItem","__typename":"TimelineTimelineItem","itemContent":{"itemType":"TimelineTweet","__typename":"TimelineTweet","tweet_results":{"result":{"__typename":"Tweet","rest_id":"\(post.id)","core":{"user_results":{"result":{"__typename":"User","rest_id":"1","core":{"name":"Synthetic","screen_name":"synthetic"}}}},"legacy":{"full_text":"Post \(post.id)","created_at":"Wed Oct 10 20:19:24 +0000 2018"}}}}}}
        """
      }
      entries.append(
        """
        {"entryId":"cursor-top-\(top)","sortIndex":"9999","content":{"entryType":"TimelineTimelineCursor","__typename":"TimelineTimelineCursor","value":"\(top)","cursorType":"Top"}}
        """
      )
      entries.append(
        """
        {"entryId":"cursor-bottom-\(bottom)","sortIndex":"0","content":{"entryType":"TimelineTimelineCursor","__typename":"TimelineTimelineCursor","value":"\(bottom)","cursorType":"Bottom"}}
        """
      )
      return Data(
        (#"{"data":{"home":{"home_timeline_urt":{"instructions":[{"type":"TimelineAddEntries","entries":["#
          + entries.joined(separator: ",")
          + #"]}]}}}}"#).utf8
      )
    }

    func requestVariables(_ request: URLRequest) throws -> JSONValue {
      if let body = request.httpBody {
        return try JSONDecoder().decode(JSONValue.self, from: body).at(["variables"]) ?? .null
      }
      let encoded = try #require(
        request.url.flatMap {
          URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems?
            .first { $0.name == "variables" }?.value
        })
      return try JSONDecoder().decode(JSONValue.self, from: Data(encoded.utf8))
    }

    let transport = ScriptedTransport([
      NetworkResponse(
        url: endpointURL, status: 200,
        body: homePage(
          posts: [("101", "200"), ("102", "100")], top: "top-1", bottom: "bottom-1")),
      NetworkResponse(
        url: endpointURL, status: 200,
        body: homePage(posts: [("103", "300")], top: "top-2", bottom: "bottom-delta")),
      NetworkResponse(
        url: endpointURL, status: 200,
        body: homePage(posts: [], top: "top-3", bottom: "bottom-empty")),
      NetworkResponse(
        url: endpointURL, status: 200,
        body: homePage(
          posts: [("104", "500"), ("105", "400")], top: "top-4", bottom: "bottom-4")),
    ])

    try await withReader(
      f.service, transport: transport, catalog: ReviewedTimelineCatalog(),
      webClient: StaticWebClientMaterial()
    ) { reader, store in
      await reader.synchronizeAccount(owner)
      let binding = try await reader.open(
        slotID: UUID(),
        query: QueryIdentity(account: owner.id, timeline: .home, sort: sort.rawValue),
        account: owner)

      // 1. Initial load: no cursor.
      #expect(try await reader.loadWithCacheResult(.refresh, binding: binding) == .saved)
      let initial = try await store.snapshot(binding).state
      #expect(initial.entries.map(\.id.entryID) == ["tweet-101", "tweet-102"])
      #expect(initial.cursors[.top] == TimelineCursor(token: "top-1"))
      #expect(initial.cursors[.bottom] == TimelineCursor(token: "bottom-1"))

      // 2. Normal refresh (showLatest: false): sends Top cursor and merges new posts.
      #expect(
        try await reader.loadWithCacheResult(.refresh, binding: binding, showLatest: false)
          == .saved)
      let merged = try await store.snapshot(binding).state
      #expect(merged.entries.map(\.id.entryID) == ["tweet-103", "tweet-101", "tweet-102"])
      #expect(merged.cursors[.top] == TimelineCursor(token: "top-2"))
      #expect(merged.cursors[.bottom] == TimelineCursor(token: "bottom-1"))

      // 3. Explicit showLatest refresh returning only cursors: omits Top cursor, preserves posts,
      //    and still resets anchor to top.
      try await store.setViewport(
        ViewportAnchor(entryID: "tweet-102", offset: 42), binding: binding)
      #expect(
        try await reader.loadWithCacheResult(.refresh, binding: binding, showLatest: true)
          == .saved)
      let cursorOnly = try await store.snapshot(binding).state
      #expect(cursorOnly.entries.map(\.id.entryID) == ["tweet-103", "tweet-101", "tweet-102"])
      #expect(cursorOnly.viewport == nil && cursorOnly.effect == .fallback(nil))
      #expect(cursorOnly.lastRefresh?.showLatest == true)
      #expect(cursorOnly.cursors[.top] == TimelineCursor(token: "top-3"))
      #expect(cursorOnly.cursors[.bottom] == TimelineCursor(token: "bottom-1"))

      // 4. Next showLatest refresh returning a full first page: omits Top cursor and replaces cleanly.
      #expect(
        try await reader.loadWithCacheResult(.refresh, binding: binding, showLatest: true)
          == .saved)
      let replaced = try await store.snapshot(binding).state
      #expect(replaced.entries.map(\.id.entryID) == ["tweet-104", "tweet-105"])
      #expect(replaced.viewport == nil && replaced.effect == .fallback(nil))
      #expect(replaced.lastRefresh?.showLatest == true)
      #expect(replaced.cursors[.top] == TimelineCursor(token: "top-4"))
      #expect(replaced.cursors[.bottom] == TimelineCursor(token: "bottom-4"))
    }

    let sent = await transport.sent
    #expect(sent.count == 4)
    #expect(try requestVariables(sent[0]).at(["cursor"]) == nil)
    #expect(try requestVariables(sent[1]).at(["cursor"]) == .string("top-1"))
    #expect(try requestVariables(sent[2]).at(["cursor"]) == nil)
    #expect(try requestVariables(sent[3]).at(["cursor"]) == nil)
  }
}

@MainActor struct SyntheticTimelineTests {
  private func entries(_ batch: NormalizedBatch) -> [TimelineItemContent] {
    batch.patch.instructions.flatMap { instruction -> [TimelineItemContent] in
      guard case .add(let entries) = instruction else { return [] }
      return entries.compactMap {
        if case .item(let item) = $0.content { item } else { nil }
      }
    }
  }

  @Test func everySyntheticPageNormalizesWithoutIssues() async throws {
    let account = AccountID(userID: "100001")
    let cases: [(QueryIdentity, Int)] = [
      (QueryIdentity(account: account, timeline: .home, sort: "ranked"), 3),
      (QueryIdentity(account: account, timeline: .notifications), 10),
      (QueryIdentity(account: account, timeline: .lists), 2),
      (QueryIdentity(account: account, timeline: .communities, owner: account.userID), 2),
      (QueryIdentity(account: account, timeline: .pinned), 2),
      (QueryIdentity(account: account, timeline: .user, owner: "900001"), 2),
      (QueryIdentity(account: account, timeline: .userName, owner: "Roost_Reader"), 1),
      (QueryIdentity(account: account, timeline: .post, owner: "800002"), 1),
      (QueryIdentity(account: account, timeline: .list, owner: "700001"), 3),
    ]
    for (query, count) in cases {
      let page = try #require(SyntheticTimelines.page(for: query, direction: .refresh))
      let batch = try await page.shape.normalize(
        page.payload, profile: SyntheticTimelines.profile,
        context: NormalizationContext(query: query, direction: .refresh, responseRevision: "t"))
      #expect(batch.issues.isEmpty, "\(query.timeline)")
      #expect(entries(batch).count == count, "\(query.timeline)")
      if query.timeline == .notifications {
        guard case .notification(let system) = entries(batch).first else {
          Issue.record("The synthetic system notification must remain the first row")
          continue
        }
        #expect(system.message?.rawText == "Synthetic account safety message")
        #expect(system.actors == [] && system.targets.isEmpty)
        #expect(system.url?.absoluteString == "https://example.invalid/safety")
        #expect(system.createdAt == Date(timeIntervalSince1970: 978_307_200.125))
      }
    }
    // Profile headers come from the authors' entity data on the home page.
    let home = try #require(
      SyntheticTimelines.page(
        for: QueryIdentity(account: account, timeline: .home), direction: .refresh))
    let batch = try await home.shape.normalize(
      home.payload, profile: SyntheticTimelines.profile,
      context: NormalizationContext(
        query: QueryIdentity(account: account, timeline: .home), direction: .refresh,
        responseRevision: "t"))
    let profile = try #require(batch.entities.users.first { $0.id.userID == "900001" })
    #expect(profile.followers == .value(1234))
    #expect(profile.following == .value(56))
    #expect(profile.posts == .value(2048))
    #expect(
      SyntheticTimelines.page(
        for: QueryIdentity(account: account, timeline: .post, owner: "unknown"),
        direction: .refresh) == nil)
    let older = try #require(
      SyntheticTimelines.page(
        for: QueryIdentity(account: account, timeline: .home), direction: .append))
    #expect(
      older.payload
        != SyntheticTimelines.page(
          for: QueryIdentity(account: account, timeline: .home), direction: .refresh)?.payload)
  }

  @Test func generatedPostsExtendOnlyTheHomeTimeline() async throws {
    let account = AccountID(userID: "100001")
    let home = QueryIdentity(account: account, timeline: .home, sort: "ranked")
    let page = try #require(SyntheticTimelines.page(for: home, direction: .refresh, extraPosts: 40))
    let batch = try await page.shape.normalize(
      page.payload, profile: SyntheticTimelines.profile,
      context: NormalizationContext(query: home, direction: .refresh, responseRevision: "t"))
    #expect(batch.issues.isEmpty)
    #expect(entries(batch).count == 43)
    let list = QueryIdentity(account: account, timeline: .list, owner: "700001")
    let other = try #require(
      SyntheticTimelines.page(for: list, direction: .refresh, extraPosts: 40))
    let listBatch = try await other.shape.normalize(
      other.payload, profile: SyntheticTimelines.profile,
      context: NormalizationContext(query: list, direction: .refresh, responseRevision: "t"))
    #expect(entries(listBatch).count == 3)
  }

  @Test func followingHasAGapWhoseFirstFillFails() async throws {
    let account = AccountID(userID: "100001")
    let following = QueryIdentity(account: account, timeline: .home, sort: "latest")
    let page = try #require(
      SyntheticTimelines.page(for: following, direction: .refresh, extraPosts: 40))
    #expect(page.failsOnce == nil)
    let batch = try await page.shape.normalize(
      page.payload, profile: SyntheticTimelines.profile,
      context: NormalizationContext(query: following, direction: .refresh, responseRevision: "t"))
    #expect(batch.issues.isEmpty)
    // Two posts with a gap between them; generated posts stay on For You.
    let items = entries(batch)
    try #require(items.count == 3)
    guard case .cursor(.gap, _) = items[1] else {
      Issue.record("The gap is not between the two posts")
      return
    }
    let fill = try #require(
      SyntheticTimelines.page(for: following, direction: .middle("cursor-gap-synthetic")))
    #expect(fill.failsOnce == "following-gap")
    let filled = try await fill.shape.normalize(
      fill.payload, profile: SyntheticTimelines.profile,
      context: NormalizationContext(
        query: following, direction: .middle("cursor-gap-synthetic"), responseRevision: "t"))
    #expect(entries(filled).count == 1)
    let once = SyntheticOnce()
    #expect(once.first("following-gap") && !once.first("following-gap"))
  }

  @Test func newerPostsGoAboveForYouOnlyWhenAsked() async throws {
    let account = AccountID(userID: "100001")
    let home = QueryIdentity(account: account, timeline: .home, sort: "ranked")
    #expect(SyntheticTimelines.isForYou(home))
    #expect(!SyntheticTimelines.isForYou(QueryIdentity(account: account, timeline: .home)))
    func posts(_ newPosts: Bool) async throws -> [String] {
      let page = try #require(
        SyntheticTimelines.page(for: home, direction: .refresh, newPosts: newPosts))
      let batch = try await page.shape.normalize(
        page.payload, profile: SyntheticTimelines.profile,
        context: NormalizationContext(query: home, direction: .refresh, responseRevision: "t"))
      #expect(batch.issues.isEmpty)
      return batch.patch.instructions.flatMap { instruction -> [String] in
        guard case .add(let entries) = instruction else { return [] }
        return entries.map(\.id.entryID)
      }
    }
    let before = try await posts(false)
    #expect(before == ["post-800001", "post-800002", "post-800003"])
    #expect(try await posts(true) == ["post-800013", "post-800012", "post-800011"] + before)
  }

  @Test func syntheticPagesCommitThroughTheReaderAndBookmarksWaitForVerification() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let challenges = ChallengeCoordinator()
    let store = TimelineStore()
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
      "roost-synthetic-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let reader = TimelineReader(
      store: store, cache: try TimelineFileCache(root: root),
      source: SyntheticTimelineDataSource(service: f.service, challenges: challenges))
    await reader.synchronizeAccount(owner)
    let home = try await reader.open(
      slotID: UUID(), query: QueryIdentity(account: owner.id, timeline: .home, sort: "ranked"),
      account: owner)
    #expect(try await reader.load(.refresh, binding: home))
    #expect(try await store.snapshot(home).posts.count == 3)
    // Following's gap fails once through the reader, keeping both posts, then fills in place.
    let following = try await reader.open(
      slotID: UUID(), query: QueryIdentity(account: owner.id, timeline: .home, sort: "latest"),
      account: owner)
    #expect(try await reader.load(.refresh, binding: following))
    let gap = try #require(
      try await store.snapshot(following).state.entries.first {
        if case .item(.cursor(.gap, _)) = $0.content { true } else { false }
      }?.id.entryID)
    await #expect(throws: URLError.self) {
      try await reader.load(.middle(gap), binding: following)
    }
    let failed = try await store.snapshot(following).state
    #expect(failed.loads[.middle(gap)] == .failed(.transport) && failed.entries.count == 3)
    #expect(try await reader.load(.middle(gap), binding: following))
    let filled = try await store.snapshot(following).state.entries.map(\.id.entryID)
    #expect(filled == ["post-800003", "post-800002", "post-800001"])
    let bookmarks = try await reader.open(
      slotID: UUID(), query: QueryIdentity(account: owner.id, timeline: .bookmarks),
      account: owner)
    let load = Task { try await reader.load(.refresh, binding: bookmarks) }
    var presentation: ChallengePresentation?
    for await pending in await challenges.presentations() where !pending.isEmpty {
      presentation = pending.first
      break
    }
    #expect(presentation?.page.host == SyntheticTimelineDataSource.challengePage.host)
    await challenges.cancel(try #require(presentation).id)
    await #expect(throws: ChallengeFailure.self) { try await load.value }
    #expect(try await store.snapshot(bookmarks).state.loads[.refresh] == .failed(.verification))
  }
}

@MainActor struct WebClientPageTests {
  @Test func redirectedAccountDocumentPresentsConfirmationAndRetriesOnceAfterCompletion()
    async throws
  {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let home = try #require(URL(string: "https://x.com/home"))
    let access = try #require(URL(string: "https://x.com/account/access?private=SYNTHETIC"))
    let transport = ScriptedTransport([
      NetworkResponse(url: home, status: 302, headers: ["Location": access.absoluteString]),
      NetworkResponse(
        url: access, status: 200, body: Data("<html>Confirm your account</html>".utf8)),
      NetworkResponse(
        url: home, status: 200, body: Data("<html>Home after confirmation</html>".utf8)),
    ])
    let reports = Mutex<[WebClientDocumentReport]>([])
    let pages = LiveWebClientPages(
      service: f.service, pipeline: try scriptedPipeline(transport), transport: transport,
      report: { report in
        guard let report = report as? WebClientDocumentReport else { return }
        reports.withLock { $0.append(report) }
      })
    let profile = try #require(f.service.browserProfile(for: owner))
    let coordinator = ChallengeCoordinator()
    let load = Task {
      try await performWithChallengeRecovery(coordinator: coordinator, account: owner) {
        try await pages.homePage(owner: owner, profile: profile)
      }
    }
    var presentation: ChallengePresentation?
    for await pending in await coordinator.presentations() where !pending.isEmpty {
      presentation = pending.first
      break
    }
    let shown = try #require(presentation)
    #expect(shown.account == owner && shown.confirmsAccount)
    #expect(shown.page == URL(string: "https://x.com/account/access"))
    #expect(await transport.sent.count == 2)
    // No Set-Cookie in either response; both still reach the value-free diagnostics.
    #expect(reports.withLock { $0.map(\.route) } == [.home, .accountAccess])
    try await f.service.importChallengeCookies([], page: shown.page, owner: owner)
    await coordinator.complete(shown.id)
    #expect(try await load.value == "<html>Home after confirmation</html>")
    #expect(await transport.sent.count == 3)
    #expect(reports.withLock { $0.map(\.route) } == [.home, .accountAccess, .home])
  }

  /// The home page is requested in the account's own context, through the reviewed X-WEB-03
  /// record: its Cookie and CSRF, no Authorization, and a Cookie rotation on the page response
  /// is persisted. The script is fetched from the CDN without any credential.
  @Test func homePageUsesTheAccountContextAndTheScriptNone() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let home = try #require(URL(string: "https://x.com/home"))
    let transport = ScriptedTransport([
      NetworkResponse(
        url: home, status: 200,
        headers: ["Set-Cookie": "ct0=SYNTHETIC-CSRF-2; Domain=.x.com; Path=/; Secure"],
        body: Data("<html>page</html>".utf8))
    ])
    let pages = LiveWebClientPages(
      service: f.service, pipeline: try scriptedPipeline(transport), transport: transport)
    let profile = try #require(f.service.browserProfile(for: owner))
    #expect(try await pages.homePage(owner: owner, profile: profile) == "<html>page</html>")
    let sent = try #require(await transport.sent.first)
    #expect(sent.url == home)
    #expect(sent.value(forHTTPHeaderField: "Cookie")?.contains("twid=u%3D100001") == true)
    #expect(sent.value(forHTTPHeaderField: "Authorization") == nil)
    #expect(sent.value(forHTTPHeaderField: "User-Agent") == profile.userAgent)
    #expect(try await currentCookies(f.service, owner: owner).csrf == "SYNTHETIC-CSRF-2")
    #expect(try await f.store.loadAccounts().accounts.first?.credential.revision == 2)

    let script = try #require(
      URL(string: "https://abs.twimg.com/responsive-web/client-web/main.0123abcd.js"))
    let entry = try #require(
      URL(string: "https://abs.twimg.com/x-web/x-web/entry-client.0123abcd.js"))
    let scripts = ScriptedTransport([
      NetworkResponse(url: script, status: 200, body: Data("script".utf8)),
      NetworkResponse(url: entry, status: 200, body: Data("entry".utf8)),
    ])
    let loader = LiveWebClientPages(
      service: f.service, pipeline: try scriptedPipeline(scripts), transport: scripts)
    #expect(try await loader.script(script, profile: profile) == "script")
    #expect(try await loader.script(entry, profile: profile) == "entry")
    let fetched = try #require(await scripts.sent.first)
    #expect(fetched.value(forHTTPHeaderField: "Cookie") == nil)
    #expect(fetched.value(forHTTPHeaderField: "Authorization") == nil)
    #expect(fetched.httpShouldHandleCookies == false)
    for foreign in [
      "https://x.com/main.0123abcd.js", "http://abs.twimg.com/responsive-web/main.js",
      "https://abs.twimg.com/other/main.js",
    ] {
      await #expect(throws: WebClientMaterialError.missingScript) {
        try await loader.script(#require(URL(string: foreign)), profile: profile)
      }
    }
    #expect(await scripts.sent.count == 2)
  }
}
