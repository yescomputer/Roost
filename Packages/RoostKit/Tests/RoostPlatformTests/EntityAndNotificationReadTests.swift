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

@MainActor struct UserProfileSourceTests {
  private actor Material: WebClientMaterialProviding {
    var calls = 0
    let second: (@Sendable () async throws -> Void)?
    init(second: (@Sendable () async throws -> Void)? = nil) { self.second = second }
    func material(for owner: AccountRef, profile: BrowserProfile) async throws -> WebClientMaterial
    {
      calls += 1
      if calls == 2 { try await second?() }
      return WebClientMaterial(
        bearer: "SYNTHETIC", sessionUserID: owner.id.userID,
        scriptURL: URL(string: "https://abs.twimg.com/responsive-web/client-web/main.01234567.js")!)
    }
    func discard(_ account: AccountID) async {}
  }
  private let lookupBody = Data(
    #"{"data":{"user":{"result":{"__typename":"User","rest_id":"200001","core":{"name":"Synthetic Reader","screen_name":"reader"},"relationship_counts":{"followers":2,"following":0}}}}}"#
      .utf8)
  private let postsBody = Data(
    #"{"data":{"user":{"result":{"__typename":"User","timeline":{"timeline":{"instructions":[{"type":"TimelineAddEntries","entries":[{"entryId":"suggestion","sortIndex":"1","content":{"__typename":"TimelineTimelineItem","itemContent":{"__typename":"TimelineUser","user_results":{"result":{"__typename":"User","rest_id":"300001","core":{"name":"Suggested","screen_name":"suggested"}}}}}}]}]}}}}}}"#
      .utf8)

  private func reader(
    _ service: AccountService, transport: ScriptedTransport,
    material: any WebClientMaterialProviding = Material(), cacheRoot: URL? = nil
  ) throws -> (TimelineReader, TimelineStore) {
    let store = TimelineStore()
    let pipeline = RequestPipeline(
      transport: transport, scheduler: try RequestScheduler(),
      clock: MonotonicRequestClock(), gate: OpenGate(), random: { 0.5 })
    let source = LiveTimelineDataSource(
      context: LiveRequestContext(
        service: service, pipeline: pipeline, challenges: ChallengeCoordinator(),
        webClient: material,
        transactions: BrowserMaterialCache(
          generator: SyntheticTransactions(fetches: MaterialFetches()))),
      catalog: ReviewedTimelineCatalog()
    )
    return (
      TimelineReader(
        store: store,
        cache: try TimelineFileCache(
          root: cacheRoot
            ?? FileManager.default.temporaryDirectory.appendingPathComponent(
              "profile-\(UUID().uuidString)")), source: source), store
    )
  }
  private func responses(byName: Bool = false) throws -> [NetworkResponse] {
    let a = try #require(
      EndpointRegistry.bundled.reviewed(byName ? .xgql439Web1 : .xgql438Web1)?.baseURL)
    let b = try #require(EndpointRegistry.bundled.reviewed(.rweb006Web1)?.baseURL)
    return [
      NetworkResponse(
        url: a, status: 200,
        headers: ["Set-Cookie": "ct0=SYNTHETIC-UPDATED; Domain=.x.com; Path=/; Secure"],
        body: lookupBody),
      NetworkResponse(url: b, status: 200, body: try postsBodyWithCursor()),
    ]
  }
  #if DEBUG
    @Test(arguments: ["missing", "wrong", "unavailable", "unknown", "visible"])
    func recoveryRequiresAFreshVisibleOwnerDespiteTheWarmOwnProfile(answer: String) async throws {
      let f = try await Fixture.make()
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      defer {
        try? FileManager.default.removeItem(at: root)
      }
      try await f.signIn("100001")
      let owner = try #require(f.service.current?.accounts.first?.reference)
      let endpoint = try #require(
        EndpointRegistry.bundled.reviewed(.xgql438Web1)?.baseURL)
      func response(type: String = "User", id: String?) throws -> NetworkResponse {
        var user: [String: JSONValue] = [
          "__typename": .string(type),
          "core": .object([
            "name": .string("Synthetic owner"), "screen_name": .string("synthetic_owner"),
          ]),
        ]
        if let id { user["rest_id"] = .string(id) }
        let body = JSONValue.object([
          "data": .object(["user": .object(["result": .object(user)])])
        ])
        return NetworkResponse(url: endpoint, status: 200, body: try JSONEncoder().encode(body))
      }
      let fresh: NetworkResponse
      switch answer {
      case "missing": fresh = try response(id: nil)
      case "wrong": fresh = try response(id: "200001")
      case "unavailable": fresh = try response(type: "UserUnavailable", id: nil)
      case "unknown": fresh = try response(type: "FutureUser", id: owner.id.userID)
      default: fresh = try response(id: owner.id.userID)
      }
      let transport = ScriptedTransport([try response(id: owner.id.userID), fresh])
      let (reader, store) = try reader(f.service, transport: transport, cacheRoot: root)
      await reader.synchronizeAccount(owner)
      let binding = try await reader.open(
        slotID: UUID(),
        query: QueryIdentity(account: owner.id, timeline: .userLookupID, owner: owner.id.userID),
        account: owner)
      #expect(try await reader.load(.refresh, binding: binding))
      #expect(
        try await store.snapshot(binding).users[UserIdentity(userID: owner.id.userID)]?.visibility
          == .visible)
      switch answer {
      case "missing", "wrong":
        let failure = await #expect(throws: RequestFailure.self) {
          try await reader.confirmRecoveryProfile(owner: owner)
        }
        if case .envelope(let envelope) = failure {
          #expect(envelope.transportStatus == 200)
          #expect(envelope.transportFailure == .invalidResponse)
        } else {
          Issue.record("The malformed fresh response must fail at the request boundary")
        }
      default:
        #expect(try await reader.confirmRecoveryProfile(owner: owner) == (answer == "visible"))
      }
      await reader.close(binding)
      let sent = await transport.sent
      #expect(sent.count == 2)
      for request in sent {
        #expect(request.httpMethod == "GET" && request.httpBody == nil)
        let url = try #require(request.url)
        #expect(url.host == endpoint.host && url.path == endpoint.path)
        let variables = try #require(
          URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
            .first { $0.name == "variables" }?.value)
        #expect(
          try JSONValue.parse(Data(variables.utf8)).at(["userId"]) == .string(owner.id.userID))
      }
    }
  #endif
  private func postsBodyWithCursor() throws -> Data {
    var response = try JSONDecoder().decode(JSONValue.self, from: postsBody)
    let cursor: JSONValue = .object([
      "entryId": .string("cursor-bottom"), "sortIndex": .string("0"),
      "content": .object([
        "entryType": .string("TimelineTimelineCursor"), "cursorType": .string("Bottom"),
        "value": .string("SYNTHETIC-OPAQUE-CURSOR"),
      ]),
    ])
    // Build a synthetic response without relying on numeric remote IDs or cursor parsing.
    let instructions = try #require(
      response.at(["data", "user", "result", "timeline", "timeline", "instructions"])?.arrayValue)
    let entries = try #require(instructions.first?.at(["entries"])?.arrayValue)
    response = .object([
      "data": .object([
        "user": .object([
          "result": .object([
            "timeline": .object([
              "timeline": .object([
                "instructions": .array([
                  .object([
                    "type": .string("TimelineAddEntries"), "entries": .array(entries + [cursor]),
                  ])
                ])
              ])
            ])
          ])
        ])
      ])
    ])
    return try JSONEncoder().encode(response)
  }

  @Test func profilePaginationSendsTheBoundOpaqueCursor() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let transport = ScriptedTransport(try responses() + responses())
    let (reader, store) = try reader(f.service, transport: transport)
    await reader.synchronizeAccount(owner)
    let binding = try await reader.open(
      slotID: UUID(), query: QueryIdentity(account: owner.id, timeline: .user, owner: "200001"),
      account: owner)
    #expect(try await reader.load(.refresh, binding: binding))
    #expect(try await reader.load(.append, binding: binding))
    // The profile and its posts are read together; a further page reads only the posts.
    let sent = await transport.sent
    #expect(sent.count == 3)
    let lastURL = try #require(sent.last?.url)
    let variables = try #require(
      URLComponents(url: lastURL, resolvingAgainstBaseURL: false)?
        .queryItems?.first { $0.name == "variables" }?.value)
    #expect(
      try JSONDecoder().decode(JSONValue.self, from: Data(variables.utf8)).at(["cursor"])
        == .string("SYNTHETIC-OPAQUE-CURSOR"))
    #expect(
      try await store.snapshot(binding).state.entries.filter {
        $0.id.entryID == UserProfileNormalizer.headerEntryID
      }.count == 1)
  }

  @Test(arguments: [false, true])
  func profileRefreshStartsAtTheFirstPageAndReplacesOldPagination(byName: Bool) async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let base = try responses(byName: byName)
    func page(_ label: String, ended: Bool = false) throws -> NetworkResponse {
      let data = Data(
        """
        {"data":{"user":{"result":{"timeline":{"timeline":{"instructions":[
        {"type":"TimelineAddEntries","entries":[
        {"entryId":"\(label)","sortIndex":"1","content":{"entryType":"TimelineTimelineItem","itemContent":{"itemType":"TimelineLabel","text":"Synthetic \(label)"}}},
        {"entryId":"top","sortIndex":"2","content":{"entryType":"TimelineTimelineCursor","cursorType":"Top","value":"SYNTHETIC-TOP-\(label)"}},
        {"entryId":"bottom","sortIndex":"0","content":{"entryType":"TimelineTimelineCursor","cursorType":"Bottom","value":"SYNTHETIC-BOTTOM-\(label)"}}
        ]}\(ended ? ",{\"type\":\"TimelineTerminateTimeline\",\"direction\":\"Bottom\"}" : "")
        ]}}}}}}
        """.utf8)
      return NetworkResponse(url: base[1].url, status: 200, body: data)
    }
    // Each refresh reads the profile and its posts; the further page reads only the posts.
    let transport = ScriptedTransport([
      base[0], try page("old", ended: true), base[0], try page("fresh"), try page("older"),
    ])
    let (reader, store) = try reader(f.service, transport: transport)
    await reader.synchronizeAccount(owner)
    let binding = try await reader.open(
      slotID: UUID(),
      query: QueryIdentity(
        account: owner.id,
        timeline: byName ? .userName : .user, owner: byName ? "reader" : "200001"),
      account: owner)
    #expect(try await reader.load(.refresh, binding: binding))
    #expect(try await store.snapshot(binding).state.loads[.append] == .exhausted)
    #expect(try await reader.load(.refresh, binding: binding))
    let refreshed = try await store.snapshot(binding).state
    #expect(refreshed.entries.map(\.id.entryID) == [UserProfileNormalizer.headerEntryID, "fresh"])
    #expect(refreshed.cursors[.bottom]?.token == "SYNTHETIC-BOTTOM-fresh")
    #expect(refreshed.loads[.append] != .exhausted)
    #expect(try await reader.load(.append, binding: binding))
    let requests = await transport.sent.filter { $0.url?.path == base[1].url.path }
    try #require(requests.count == 3)
    var cursors: [String?] = []
    for request in requests {
      let url = try #require(request.url)
      let value = try #require(
        URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
          .first { $0.name == "variables" }?.value)
      cursors.append(
        try JSONDecoder().decode(JSONValue.self, from: Data(value.utf8)).at(["cursor"])?.stringValue
      )
    }
    #expect(cursors == [nil, nil, "SYNTHETIC-BOTTOM-fresh"])
  }

  @Test func profileCatalogAcceptsOnlyFirstPageAndExplicitBottomPagination() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let browser = try #require(f.service.browserProfile(for: owner))
    let query = QueryIdentity(account: owner.id, timeline: .userPosts, owner: "200001")
    let profile = try #require(ReviewedTimelineCatalog().profile(for: query, browser: browser))
    let cursor = TimelineCursor(token: "SYNTHETIC-CURSOR")
    let refresh = try profile.payload(
      TimelinePageRequest(query: query, direction: .refresh, cursor: cursor))
    #expect(refresh.variables["cursor"] == nil)
    #expect(refresh.variables["userId"] == .string("200001"))
    let append = try profile.payload(
      TimelinePageRequest(query: query, direction: .append, cursor: cursor))
    #expect(append.variables["cursor"] == .string("SYNTHETIC-CURSOR"))
    #expect(throws: TimelineReadError.unconfigured) {
      try profile.payload(TimelinePageRequest(query: query, direction: .append, cursor: nil))
    }
    #expect(throws: TimelineReadError.unconfigured) {
      try profile.payload(TimelinePageRequest(query: query, direction: .prepend, cursor: cursor))
    }
  }

  /// A username page's further pages follow the account its cursor was issued for, without
  /// looking the username up again; a reassigned username never mixes two accounts' posts.
  @Test func usernameAppendFollowsTheCursorsAccountWithoutALookup() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let first = try responses(byName: true)
    let transport = ScriptedTransport(first + [first[1]])
    let (reader, _) = try reader(f.service, transport: transport)
    await reader.synchronizeAccount(owner)
    let binding = try await reader.open(
      slotID: UUID(),
      query: QueryIdentity(account: owner.id, timeline: .userName, owner: "reader"),
      account: owner)
    #expect(try await reader.load(.refresh, binding: binding))
    #expect(try await reader.load(.append, binding: binding))
    let sent = await transport.sent
    #expect(sent.count == 3)
    let lastURL = try #require(sent.last?.url)
    let encoded = try #require(
      URLComponents(url: lastURL, resolvingAgainstBaseURL: false)?
        .queryItems?.first { $0.name == "variables" }?.value)
    #expect(
      try JSONDecoder().decode(JSONValue.self, from: Data(encoded.utf8)).at(["userId"])
        == .string("200001"))
    // The append went straight to the posts endpoint; the username was looked up only once.
    let lookup = try #require(EndpointRegistry.bundled.reviewed(.xgql439Web1)?.baseURL)
    let posts = try #require(EndpointRegistry.bundled.reviewed(.rweb006Web1)?.baseURL)
    #expect(sent.map { $0.url?.path } == [lookup.path, posts.path, posts.path])
  }

  @Test func profileAndPostsCommitAtomicallyAcrossTheirOwnCookieRotation() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let transport = ScriptedTransport(try responses())
    let (reader, store) = try reader(f.service, transport: transport)
    await reader.synchronizeAccount(owner)
    let binding = try await reader.open(
      slotID: UUID(), query: QueryIdentity(account: owner.id, timeline: .user, owner: "200001"),
      account: owner)
    #expect(try await reader.load(.refresh, binding: binding))
    let snapshot = try await store.snapshot(binding)
    #expect(snapshot.state.entries.count == 2)
    #expect(snapshot.state.entries.first?.id.entryID == UserProfileNormalizer.headerEntryID)
    #expect(snapshot.users[UserIdentity(userID: "200001")]?.name == "Synthetic Reader")
    // Both reads start together, so each carries the session's Cookie at that moment.
    let sent = await transport.sent
    try #require(sent.count == 2)
    let postsRequest = try #require(
      sent.first { $0.url?.lastPathComponent.hasPrefix("UserBy") == false })
    let sentURL = try #require(postsRequest.url)
    let query = try #require(
      URLComponents(url: sentURL, resolvingAgainstBaseURL: false)?.queryItems?
        .first { $0.name == "variables" }?.value)
    #expect(
      try JSONDecoder().decode(JSONValue.self, from: Data(query.utf8)).at(["userId"])
        == .string("200001"))
  }
  @Test func aChangedAccountBetweenStagesPublishesNoProfileAndSendsNoPostsRequest() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    try await f.signIn("100002")
    try await f.service.select(AccountID(userID: "100001"))
    let owner = try #require(
      f.service.current?.accounts.first { $0.id.userID == "100001" }?.reference)
    let transport = ScriptedTransport(try responses(byName: true))
    let material = Material(second: { [service = f.service] in
      try await service.select(AccountID(userID: "100002"))
    })
    let (reader, store) = try reader(f.service, transport: transport, material: material)
    await reader.synchronizeAccount(owner)
    let binding = try await reader.open(
      slotID: UUID(),
      query: QueryIdentity(account: owner.id, timeline: .userName, owner: "reader"),
      account: owner)
    await #expect(throws: (any Error).self) { try await reader.load(.refresh, binding: binding) }
    #expect(await transport.sent.count == 1)
    #expect(try await store.snapshot(binding).state.entries.isEmpty)
  }
}

@MainActor struct BookmarkReadTests {
  private struct Material: WebClientMaterialProviding {
    func material(for owner: AccountRef, profile: BrowserProfile) async throws -> WebClientMaterial
    {
      WebClientMaterial(
        bearer: "SYNTHETIC", sessionUserID: owner.id.userID,
        scriptURL: URL(string: "https://abs.twimg.com/responsive-web/client-web/main.01234567.js")!)
    }
    func discard(_ account: AccountID) async {}
  }

  @Test func bookmarksPageOnlyWithTheBottomCursorAndAFullRefreshReplacesThem() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let url = try #require(EndpointRegistry.bundled.reviewed(.rweb007Web1)?.baseURL)
    let cursors =
      #"{"entryId":"top","sortIndex":"2","content":{"entryType":"TimelineTimelineCursor","cursorType":"Top","value":"SYNTHETIC-TOP"}},{"entryId":"bottom","sortIndex":"0","content":{"entryType":"TimelineTimelineCursor","cursorType":"Bottom","value":"SYNTHETIC-BOTTOM","stopOnEmptyResponse":true}}"#
    let first = Data(
      (#"{"data":{"bookmark_timeline_v2":{"timeline":{"instructions":[{"type":"TimelineAddEntries","entries":[{"entryId":"old","sortIndex":"1","content":{"entryType":"TimelineTimelineItem","itemContent":{"itemType":"TimelineLabel","text":"Synthetic stale content"}}},"#
        + cursors + "]}]}}}}").utf8)
    // X's last page: no entries, and the cursors it was asked with.
    let end = Data(
      (#"{"data":{"bookmark_timeline_v2":{"timeline":{"instructions":[{"type":"TimelineAddEntries","entries":["#
        + cursors + #"]}],"responseObjects":{}}}}}"#).utf8)
    let empty = Data(
      #"{"data":{"bookmark_timeline_v2":{"timeline":{"instructions":[],"responseObjects":{}}}}}"#
        .utf8)
    let transport = ScriptedTransport([
      NetworkResponse(url: url, status: 200, body: first),
      NetworkResponse(url: url, status: 200, body: end),
      NetworkResponse(url: url, status: 200, body: empty),
    ])
    let store = TimelineStore()
    let pipeline = RequestPipeline(
      transport: transport, scheduler: try RequestScheduler(),
      clock: MonotonicRequestClock(), gate: OpenGate(), random: { 0.5 })
    let source = LiveTimelineDataSource(
      context: LiveRequestContext(
        service: f.service, pipeline: pipeline, challenges: ChallengeCoordinator(),
        webClient: Material(),
        transactions: BrowserMaterialCache(
          generator: SyntheticTransactions(fetches: MaterialFetches()))),
      catalog: ReviewedTimelineCatalog()
    )
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let reader = TimelineReader(
      store: store, cache: try TimelineFileCache(root: root), source: source)
    await reader.synchronizeAccount(owner)
    let binding = try await reader.open(
      slotID: UUID(), query: QueryIdentity(account: owner.id, timeline: .bookmarks), account: owner
    )
    #expect(try await reader.load(.refresh, binding: binding))
    #expect(try await store.snapshot(binding).state.entries.count == 1)
    #expect(try await reader.load(.append, binding: binding))
    let ended = try await store.snapshot(binding).state
    #expect(ended.entries.count == 1)
    #expect(ended.loads[.append] == .exhausted)
    #expect(try await reader.load(.refresh, binding: binding))
    #expect(try await store.snapshot(binding).state.entries.isEmpty)
    #expect(try await store.snapshot(binding).state.cursors.isEmpty)
    var sentCursors: [String?] = []
    for request in await transport.sent {
      let requestURL = try #require(request.url)
      let query = try #require(
        URLComponents(url: requestURL, resolvingAgainstBaseURL: false)?.queryItems?
          .first { $0.name == "variables" }?.value)
      let variables = try JSONDecoder().decode(JSONValue.self, from: Data(query.utf8))
      sentCursors.append(variables.at(["cursor"])?.stringValue)
      #expect(request.httpMethod == "GET")
    }
    // Refreshes never send the Top cursor; the next page sends only the Bottom one.
    #expect(sentCursors == [nil, "SYNTHETIC-BOTTOM", nil])
  }

  @Test(arguments: ["bookmarks-web", "bookmarks-roost-1", "bookmarks-roost-2", "bookmarks-roost-3"])
  func capturedEmptyBookmarksAreAValidClearingSnapshot(_ name: String) async throws {
    let url = try #require(
      Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures/RWEB-007")
    )
    let fixture = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
    let data = try #require(fixture.at(["payload", "data"]))
    let profile = try NormalizationProfile(
      name: "bookmarks", version: 1,
      timelinePath: ["bookmark_timeline_v2", "timeline"], indexUnit: .unicodeScalar)
    let batch = try await TimelineResponseShape.urtSnapshot.normalize(
      data, profile: profile,
      context: NormalizationContext(
        query: QueryIdentity(account: AccountID(userID: "fixture"), timeline: .bookmarks),
        direction: .refresh, responseRevision: "fixture"))
    #expect(batch.entities.posts.isEmpty)
    #expect(batch.issues.isEmpty)
    #expect(batch.patch.instructions == [.clear])
  }

  @Test(arguments: [
    "bookmarks-post-web", "bookmarks-post-roost-1", "bookmarks-post-roost-2",
    "bookmarks-post-roost-3",
  ])
  func capturedBookmarkPagesReplaceTheSnapshotWithTheirPost(_ name: String) async throws {
    let batch = try await Self.normalize(name, direction: .refresh)
    #expect(batch.entities.posts.count == 1)
    #expect(batch.entities.users.count == 1)
    // Roost's own reads had no issues; the redaction masks these fields.
    let masked: Set<String> = ["image_url", "created_at_ms", "count"]
    #expect(
      batch.issues.allSatisfy {
        masked.contains($0.path.last ?? "")
          || ($0.reason == .invalidItem
            && [
              ["banner", "image_url"], ["website", "url"], ["core", "created_at"],
            ].contains($0.path))
      })
    #expect(batch.patch.instructions.first == .clear)
    #expect(batch.patch.cursors[.top] != nil)
    #expect(batch.patch.cursors[.bottom] != nil)
  }

  @Test(arguments: ["bookmarks-end-web", "bookmarks-end-roost-1"])
  func capturedLastBookmarkPageAddsNothingAndKeepsTheSnapshot(_ name: String) async throws {
    let batch = try await Self.normalize(name, direction: .append)
    #expect(batch.entities.posts.isEmpty)
    #expect(batch.issues.isEmpty)
    #expect(!batch.patch.instructions.contains(.clear))
    #expect(batch.patch.cursors[.bottom] != nil)
  }

  private static func normalize(_ name: String, direction: LoadDirection) async throws
    -> NormalizedBatch
  {
    let url = try #require(
      Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures/RWEB-007")
    )
    let fixture = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
    let data = try #require(fixture.at(["payload", "data"]))
    let profile = try NormalizationProfile(
      name: "bookmarks", version: 1,
      timelinePath: ["bookmark_timeline_v2", "timeline"], indexUnit: .unicodeScalar)
    return try await TimelineResponseShape.urtSnapshot.normalize(
      data, profile: profile,
      context: NormalizationContext(
        query: QueryIdentity(account: AccountID(userID: "fixture"), timeline: .bookmarks),
        direction: direction, responseRevision: "fixture"))
  }
}

/// A list's page (RWEB-012 then RWEB-003) or a community's (RWEB-015 then RWEB-004): a refresh
/// reads the subject and its posts under one request lease, the subject becomes the page's
/// header, and further pages read posts only.
@MainActor struct ListPageReadTests {
  private struct Material: WebClientMaterialProviding {
    func material(for owner: AccountRef, profile: BrowserProfile) async throws -> WebClientMaterial
    {
      WebClientMaterial(
        bearer: "SYNTHETIC", sessionUserID: owner.id.userID,
        scriptURL: URL(string: "https://abs.twimg.com/responsive-web/client-web/main.01234567.js")!)
    }
    func discard(_ account: AccountID) async {}
  }

  /// Every request description except the list header, as before it was enabled.
  private struct WithoutHeader: TimelineRequestCatalog {
    let base = ReviewedTimelineCatalog()
    func profile(for query: QueryIdentity, browser: BrowserProfile) -> TimelineRequestProfile? {
      query.timeline == .listHeader ? nil : base.profile(for: query, browser: browser)
    }
  }

  private static let header = Data(
    #"{"data":{"list":{"id_str":"7001","name":"Swift folks","description":"","mode":"Public","member_count":12,"subscriber_count":340,"following":false,"user_results":{"result":{"__typename":"User","core":{"screen_name":"owner"}}}}}}"#
      .utf8)

  private static func posts(_ label: String, cursor: String) -> Data {
    Data(
      (#"{"data":{"list":{"tweets_timeline":{"timeline":{"instructions":[{"type":"TimelineAddEntries","entries":[{"entryId":""#
        + label
        + #"","sortIndex":"5","content":{"entryType":"TimelineTimelineItem","itemContent":{"itemType":"TimelineLabel","text":"Synthetic"}}},{"entryId":"bottom-"#
        + label
        + #"","sortIndex":"0","content":{"entryType":"TimelineTimelineCursor","cursorType":"Bottom","value":""#
        + cursor + #""}}]}]}}}}}"#).utf8)
  }

  private func reader(
    _ f: Fixture, catalog: any TimelineRequestCatalog, transport: ScriptedTransport
  ) throws -> (TimelineReader, TimelineStore, URL) {
    let store = TimelineStore()
    let pipeline = RequestPipeline(
      transport: transport, scheduler: try RequestScheduler(),
      clock: MonotonicRequestClock(), gate: OpenGate(), random: { 0.5 })
    let source = LiveTimelineDataSource(
      context: LiveRequestContext(
        service: f.service, pipeline: pipeline, challenges: ChallengeCoordinator(),
        webClient: Material(),
        transactions: BrowserMaterialCache(
          generator: SyntheticTransactions(fetches: MaterialFetches()))),
      catalog: catalog
    )
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    return (
      TimelineReader(store: store, cache: try TimelineFileCache(root: root), source: source),
      store, root
    )
  }

  private static func variables(_ request: URLRequest) throws -> JSONValue {
    let url = try #require(request.url)
    let value = try #require(
      URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
        .first { $0.name == "variables" }?.value)
    return try JSONDecoder().decode(JSONValue.self, from: Data(value.utf8))
  }

  @Test func refreshesReadTheListThenItsPostsAndFurtherPagesOnlyPosts() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let headerURL = try #require(EndpointRegistry.bundled.reviewed(.rweb012Web1)?.baseURL)
    let postsURL = try #require(EndpointRegistry.bundled.reviewed(.rweb003Web1)?.baseURL)
    let transport = ScriptedTransport([
      NetworkResponse(url: headerURL, status: 200, body: Self.header),
      NetworkResponse(url: postsURL, status: 200, body: Self.posts("first", cursor: "SYN-2")),
      NetworkResponse(url: postsURL, status: 200, body: Self.posts("second", cursor: "SYN-3")),
    ])
    let (reader, store, root) = try reader(
      f, catalog: ReviewedTimelineCatalog(), transport: transport)
    defer { try? FileManager.default.removeItem(at: root) }
    await reader.synchronizeAccount(owner)
    let binding = try await reader.open(
      slotID: UUID(), query: QueryIdentity(account: owner.id, timeline: .list, owner: "7001"),
      account: owner)
    #expect(try await reader.load(.refresh, binding: binding))
    let first = try await store.snapshot(binding).state
    #expect(
      first.entries.map(\.id.entryID).prefix(2) == [ListHeaderNormalizer.headerEntryID, "first"])
    #expect(first.entries.first?.pinned == true)
    guard case .item(.list(let list)) = first.entries.first?.content else {
      Issue.record("No header")
      return
    }
    #expect(list.name == "Swift folks" && list.ownerUsername == "owner" && list.isPrivate == false)
    #expect(list.subscriberCount == 340)
    #expect(try await reader.load(.append, binding: binding))
    #expect(
      try await store.snapshot(binding).state.entries.first?.id.entryID
        == ListHeaderNormalizer.headerEntryID)
    // The header and the first posts page are read together, in either order.
    let sent = await transport.sent
    #expect(
      sent.prefix(2).compactMap { $0.url?.lastPathComponent }.sorted() == [
        "ListByRestId", "ListLatestTweetsTimeline",
      ])
    #expect(sent.last?.url?.lastPathComponent == "ListLatestTweetsTimeline")
    let header = try #require(sent.prefix(2).first { $0.url?.lastPathComponent == "ListByRestId" })
    let posts = try #require(sent.prefix(2).first { $0.url?.lastPathComponent != "ListByRestId" })
    #expect(try Self.variables(header).at(["listId"]) == .string("7001"))
    #expect(try Self.variables(posts).at(["cursor"]) == nil)
    #expect(try Self.variables(sent[2]).at(["cursor"]) == .string("SYN-2"))
    #expect(try Self.variables(sent[2]).at(["listId"]) == .string("7001"))
  }

  /// A community's page, in either order, reads the community before its posts.
  @Test(arguments: ["latest", "top"])
  func communityPagesReadTheCommunityThenItsPosts(_ sort: String) async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let headerURL = try #require(EndpointRegistry.bundled.reviewed(.rweb015Web1)?.baseURL)
    let postsURL = try #require(EndpointRegistry.bundled.reviewed(.rweb004Web1)?.baseURL)
    let header = Data(
      #"{"data":{"communityResults":{"result":{"__typename":"Community","id_str":"6001","name":"Swift folks","description":"About Swift.","member_count":1200,"role":"Member","join_policy":"Open","rules":[{"rest_id":"1","name":"Be kind","description":"No insults."},{"rest_id":"2","name":"On topic","description":""}]}}}}"#
        .utf8)
    let posts = Data(
      #"{"data":{"communityResults":{"result":{"ranked_community_timeline":{"timeline":{"instructions":[{"type":"TimelineAddEntries","entries":[{"entryId":"first","sortIndex":"5","content":{"entryType":"TimelineTimelineItem","itemContent":{"itemType":"TimelineLabel","text":"Synthetic"}}}]}]}}}}}}"#
        .utf8)
    let transport = ScriptedTransport([
      NetworkResponse(url: headerURL, status: 200, body: header),
      NetworkResponse(url: postsURL, status: 200, body: posts),
    ])
    let (reader, store, root) = try reader(
      f, catalog: ReviewedTimelineCatalog(), transport: transport)
    defer { try? FileManager.default.removeItem(at: root) }
    await reader.synchronizeAccount(owner)
    let binding = try await reader.open(
      slotID: UUID(),
      query: QueryIdentity(account: owner.id, timeline: .community, owner: "6001", sort: sort),
      account: owner)
    #expect(try await reader.load(.refresh, binding: binding))
    let state = try await store.snapshot(binding).state
    #expect(state.entries.first?.id.entryID == CommunityHeaderNormalizer.headerEntryID)
    guard case .item(.community(let community)) = state.entries.first?.content else {
      Issue.record("No header")
      return
    }
    #expect(community.name == "Swift folks" && community.description == "About Swift.")
    #expect(community.memberCount == 1200 && community.role == "Member")
    #expect(community.joinPolicy == "Open")
    #expect(
      community.rules == [
        CommunityRule(name: "Be kind", description: "No insults."), CommunityRule(name: "On topic"),
      ])
    // The header and the posts are read together, in either order.
    let sent = await transport.sent
    #expect(
      Set(sent.compactMap { $0.url?.lastPathComponent }) == [
        "CommunitiesFetchOneQuery", "CommunityTweetsTimeline",
      ])
    let variables = try Self.variables(
      try #require(sent.first { $0.url?.lastPathComponent == "CommunitiesFetchOneQuery" }))
    #expect(variables.at(["communityId"]) == .string("6001"))
    #expect(variables.at(["includeProfessionalCategory"]) == .bool(true))
  }

  @Test func withoutTheHeaderReadAListRefreshesItsPostsAlone() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let postsURL = try #require(EndpointRegistry.bundled.reviewed(.rweb003Web1)?.baseURL)
    let transport = ScriptedTransport([
      NetworkResponse(url: postsURL, status: 200, body: Self.posts("first", cursor: "SYN-2"))
    ])
    let (reader, store, root) = try reader(f, catalog: WithoutHeader(), transport: transport)
    defer { try? FileManager.default.removeItem(at: root) }
    await reader.synchronizeAccount(owner)
    let binding = try await reader.open(
      slotID: UUID(), query: QueryIdentity(account: owner.id, timeline: .list, owner: "7001"),
      account: owner)
    #expect(try await reader.load(.refresh, binding: binding))
    #expect(try await store.snapshot(binding).state.entries.first?.id.entryID == "first")
    #expect(await transport.sent.map { $0.url?.lastPathComponent } == ["ListLatestTweetsTimeline"])
  }

  /// A header naming another list fails the whole refresh; nothing is committed.
  @Test func aHeaderForAnotherListCommitsNothing() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let headerURL = try #require(EndpointRegistry.bundled.reviewed(.rweb012Web1)?.baseURL)
    let transport = ScriptedTransport([
      NetworkResponse(url: headerURL, status: 200, body: Self.header)
    ])
    let (reader, store, root) = try reader(
      f, catalog: ReviewedTimelineCatalog(), transport: transport)
    defer { try? FileManager.default.removeItem(at: root) }
    await reader.synchronizeAccount(owner)
    let binding = try await reader.open(
      slotID: UUID(), query: QueryIdentity(account: owner.id, timeline: .list, owner: "9999"),
      account: owner)
    await #expect(throws: (any Error).self) { try await reader.load(.refresh, binding: binding) }
    #expect(try await store.snapshot(binding).state.entries.isEmpty)
    // The posts may already have been requested beside the header; neither is committed.
    #expect(await transport.sent.count >= 1)
  }
}

struct NotificationReadTests {
  @Test func reviewedNotificationPaginationBindsCursorAndCountToDirection() throws {
    let browser = try BrowserProfile(
      userAgent: "SYNTHETIC-WebKit/1", acceptLanguage: "en", source: .runtime)
    let query = QueryIdentity(account: AccountID(userID: "SYNTHETIC"), timeline: .notifications)
    let profile = try #require(ReviewedTimelineCatalog().profile(for: query, browser: browser))
    let cursor = TimelineCursor(token: "SYNTHETIC-BOTTOM")
    #expect(profile.acceptsCursor)
    let refresh = try profile.payload(
      TimelinePageRequest(query: query, direction: .refresh, cursor: cursor))
    #expect(refresh.variables["cursor"] == nil)
    #expect(refresh.variables["timeline_type"] == .string("All"))
    #expect(refresh.variables["count"] == .integer(20))
    let append = try profile.payload(
      TimelinePageRequest(query: query, direction: .append, cursor: cursor))
    #expect(append.variables["cursor"] == .string("SYNTHETIC-BOTTOM"))
    #expect(append.variables["count"] == .integer(40))
    for direction in [LoadDirection.prepend, .middle("gap"), .module("module")] {
      #expect(throws: TimelineReadError.unconfigured) {
        try profile.payload(TimelinePageRequest(query: query, direction: direction, cursor: cursor))
      }
    }
  }

  @Test(arguments: [
    "notifications-web", "notifications-roost-1", "notifications-roost-2", "notifications-roost-3",
  ])
  func emptyNotificationsKeepRedactedUnreadBoundaryExplicitlyUnknown(_ name: String) async throws {
    let url = try #require(
      Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures/RWEB-008")
    )
    let fixture = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
    let data = try #require(fixture.at(["payload", "data"]))
    let profile = try NormalizationProfile(
      name: "notifications", version: 1,
      timelinePath: ["viewer_v2", "user_results", "result", "notification_timeline", "timeline"],
      indexUnit: .unicodeScalar)
    let batch = try await TimelineResponseShape.urtSnapshot.normalize(
      data, profile: profile,
      context: NormalizationContext(
        query: QueryIdentity(account: AccountID(userID: "fixture"), timeline: .notifications),
        direction: .refresh, responseRevision: "fixture"))
    #expect(batch.entities.posts.isEmpty)
    #expect(batch.patch.instructions.contains(.clear))
    #expect(batch.patch.instructions.contains(.clearUnread))
    #expect(
      batch.patch.instructions.contains(.unreadUnavailable))
    #expect(batch.issues.count == 1)
    #expect(batch.issues.allSatisfy { $0.reason == .invalidItem })
    #expect(batch.patch.cursors[.top] != nil)
    #expect(batch.patch.cursors[.bottom] == nil)
  }
}

/// X's translation (X-REST-32) through the account's request context: the reviewed record's
/// request, the recorded answers and what happens without its prerequisites.
@MainActor struct PostTranslatorTests {
  private struct Material: WebClientMaterialProviding {
    func material(for owner: AccountRef, profile: BrowserProfile) async throws
      -> WebClientMaterial
    {
      WebClientMaterial(
        bearer: "SYNTHETIC-WEB", sessionUserID: owner.id.userID,
        scriptURL: URL(string: "https://abs.twimg.com/responsive-web/client-web/main.0a.js")!)
    }
    func discard(_ account: AccountID) async {}
  }

  /// A recorded answer as X sent it: the fixture's lines, one JSON object per line.
  static func stream(_ name: String) throws -> Data {
    let url = try #require(
      Bundle.module.url(
        forResource: name, withExtension: "json", subdirectory: "Fixtures/X-REST-32"))
    let fixture = try #require(
      try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    #expect(fixture["contractID"] as? String == "X-REST-32")
    let lines = try #require(fixture["payload"] as? [Any])
    let encoded = try lines.map {
      String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self)
    }
    return Data(encoded.joined(separator: "\n").utf8)
  }

  private func pipeline(_ transport: ScriptedTransport) throws -> RequestPipeline {
    let clock = MonotonicRequestClock()
    return RequestPipeline(
      transport: transport,
      scheduler: try RequestScheduler(maximumRequests: 100, maximumPerOrigin: 20, clock: clock),
      clock: clock, gate: OpenGate(),
      random: { 0.5 })
  }

  /// Every recorded answer reads as a translation, including one that X ended with an error
  /// line after its entities.
  @Test(arguments: [
    "stream-en", "stream-en-entities", "stream-zh", "stream-single-line", "stream-trailing-error",
  ])
  func recordedAnswersDecode(_ name: String) throws {
    let text = try #require(XPostTranslation.decode(try Self.stream(name)))
    #expect(text.rawText.hasPrefix("[redacted]"))
  }

  @Test func reviewedTranslationIsSentFromItsRecordAndBoundToTheRevision() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let record = try #require(
      EndpointRegistry.bundled.reviewed.first { $0.contractID == "X-REST-32" })
    let url = try #require(record.baseURL)
    let cut = Data(
      (#"{"result":{"content_type":"POST","text":"Half"}}"# + "\n"
        + #"{"error":{"code":60,"message":"SYNTHETIC"}}"#).utf8)
    let transport = ScriptedTransport([
      NetworkResponse(url: url, status: 200, body: try Self.stream("stream-en")),
      NetworkResponse(url: url, status: 200, body: cut),
    ])
    let reports = Mutex<[TranslationRequestReport]>([])
    let translator = LivePostTranslator(
      context: LiveRequestContext(
        service: f.service, pipeline: try pipeline(transport), challenges: ChallengeCoordinator(),
        webClient: Material(),
        transactions: BrowserMaterialCache(
          generator: SyntheticTransactions(fetches: MaterialFetches())),
        report: { report in
          guard let report = report as? TranslationRequestReport else { return }
          reports.withLock { $0.append(report) }
        }),
      catalog: ReviewedTranslationCatalog()
    )
    let request = PostTranslationRequest(
      owner: owner, post: PostIdentity(postID: "1790000000000000001"), textRevision: "rev-1",
      target: "zh")
    let result = try await translator.translate(request)
    #expect(result.sourceRevision == "rev-1" && result.provider == Translation.xProvider)
    #expect(result.text.hasPrefix("[redacted]"))
    let sent = try #require(await transport.sent.first)
    #expect(sent.httpMethod == "POST")
    #expect(sent.url == URL(string: "https://api.x.com/2/grok/translation.json"))
    #expect(sent.value(forHTTPHeaderField: "Content-Type") == "text/plain;charset=UTF-8")
    #expect(
      sent.httpBody
        == Data(#"{"content_type":"POST","dst_lang":"zh","id":"1790000000000000001"}"#.utf8))
    #expect(sent.value(forHTTPHeaderField: "Authorization") == "Bearer SYNTHETIC-WEB")
    #expect(sent.value(forHTTPHeaderField: "x-csrf-token") == "SYNTHETIC-CSRF")
    #expect(sent.value(forHTTPHeaderField: "x-client-transaction-id") == "SYNTHETIC-m1-POST")
    #expect(sent.value(forHTTPHeaderField: "x-twitter-auth-type") == "OAuth2Session")
    // An answer cut off before its entities is a failure, never a partial translation.
    await #expect(throws: PostTranslationError.failed) { try await translator.translate(request) }
    #expect(reports.withLock { $0.map(\.outcome) }.first == "committed")
    #expect(reports.withLock { $0.first?.characters ?? 0 } == result.text.count)
    #expect(reports.withLock { $0.count } == 2)

    // Without web client material, a transaction ID generator or a reviewed record nothing is
    // sent and the translation reports unavailable.
    let untouched = ScriptedTransport([])
    for unusable in [
      LivePostTranslator(
        context: LiveRequestContext(
          service: f.service, pipeline: try pipeline(untouched), challenges: ChallengeCoordinator(),
          webClient: nil,
          transactions: BrowserMaterialCache(
            generator: SyntheticTransactions(fetches: MaterialFetches()))),
        catalog: ReviewedTranslationCatalog()
      ),
      LivePostTranslator(
        context: LiveRequestContext(
          service: f.service, pipeline: try pipeline(untouched), challenges: ChallengeCoordinator(),
          webClient: Material(), transactions: nil),
        catalog: ReviewedTranslationCatalog()
      ),
      LivePostTranslator(
        context: LiveRequestContext(
          service: f.service, pipeline: try pipeline(untouched), challenges: ChallengeCoordinator(),
          webClient: Material(),
          transactions: BrowserMaterialCache(
            generator: SyntheticTransactions(fetches: MaterialFetches()))),
        catalog: nil
      ),
    ] {
      await #expect(throws: PostTranslationError.unavailable) {
        try await unusable.translate(request)
      }
    }
    #expect(await untouched.sent.isEmpty)
  }
}

/// Likes, reposts and bookmarks through the account's request context: the reviewed records'
/// requests, the recorded answers, the business code that means "already so", and what happens
/// without the prerequisites.
