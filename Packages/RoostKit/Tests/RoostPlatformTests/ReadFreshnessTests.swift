import Foundation
import RoostApplication
import RoostContracts
import RoostDomain
import RoostIdentity
import RoostLive
import RoostNetworking
import RoostPersistence
import RoostPlatform
import RoostProtocol
import RoostTestSupport
import Testing

@testable import RoostLive
@testable import RoostUI

/// Holds an already formed response. The server remains free to answer newer requests.
private actor ReadSnapshotBoundary: HTTPTransport {
  let base: PostActionsTestTransport
  let entered = TestEvents<Void>()
  let release = TestSuspension()
  var path: String?
  var gets = 0
  let fixture: Data?
  init(_ base: PostActionsTestTransport, fixture: Data? = nil) {
    self.base = base
    self.fixture = fixture
  }
  func arm(_ path: String = "TweetDetail") { self.path = path }
  func send(_ request: URLRequest, maximumBytes: Int) async throws -> NetworkResponse {
    let isRead = fixture != nil || request.httpMethod != "POST"
    if isRead { gets += 1 }
    let response: NetworkResponse
    if let fixture {
      response = NetworkResponse(url: try #require(request.url), status: 200, body: fixture)
    } else {
      response = try await base.send(request, maximumBytes: maximumBytes)
    }
    if isRead, request.url?.lastPathComponent == path {
      path = nil
      entered.send(())
      try await release.wait()
    }
    return response
  }
}

@MainActor @Suite(.serialized, .timeLimit(.minutes(2))) struct ReadFreshnessTests {
  private let post = PostIdentity(postID: "SYNTHETIC-post")
  private func context(_ s: PostActionsTestSystem, _ boundary: ReadSnapshotBoundary) throws
    -> LiveRequestContext
  {
    LiveRequestContext(
      service: s.base.accounts,
      pipeline: RequestPipeline(
        transport: boundary,
        scheduler: try RequestScheduler(maximumRequests: 100, maximumPerOrigin: 20)),
      webClient: s.material,
      transactions: BrowserMaterialCache(generator: PostActionTestTransactions(fault: .none)))
  }
  private func ticket(_ store: TimelineStore, _ owner: AccountRef) async throws
    -> TimelineLoadTicket
  {
    let binding = try await store.bind(
      slotID: UUID(), query: QueryIdentity(account: owner.id, timeline: .post, owner: post.postID),
      account: owner)
    return try await store.begin(.refresh, binding: binding)
  }
  private func install(
    _ delivery: TimelineReadDelivery, _ ticket: TimelineLoadTicket, _ store: TimelineStore,
    _ source: LiveTimelineDataSource
  ) async throws -> PostRowModel {
    try await source.validate(delivery.lease)
    try await store.commit(delivery.batch, ticket: ticket, lease: delivery.lease)
    await source.release(delivery.lease)
    let rows = try await TimelineProjector().project(store.snapshot(ticket.binding))
    return try #require(
      rows.flatMap(\.children).compactMap {
        if case .post(let row) = $0.content { return row }
        return nil
      }.first)
  }

  @Test func coalescedPrewriteResponseCannotReplaceMuteACK() async throws {
    let s = try await PostActionsTestSystem.make()
    defer { s.base.close() }
    let boundary = ReadSnapshotBoundary(s.transport)
    let context = try context(s, boundary)
    let store = TimelineStore(observations: context.observations)
    let source = LiveTimelineDataSource(context: context, catalog: ReviewedTimelineCatalog())
    let seed = try await ticket(store, s.base.owner)
    let initial = try await install(source.fetch(seed), seed, store, source)
    await s.transport.configureMuteField(true)
    await boundary.arm()
    let old = try await ticket(store, s.base.owner)
    let first = Task { try await source.fetch(old) }
    _ = try await boundary.entered.next()
    await s.transport.configureMuteField(false)
    let live = LivePostActions(context: context)
    let model = PostActionsModel(muting: live, analytics: live, owner: s.base.owner)
    await model.changeMute(true, post: initial)
    #expect(model.muteValue(initial) == true)
    await s.transport.configureMuteField(true)
    let newer = try await ticket(store, s.base.owner)
    let flights = await context.sender.pipeline.debugReadFlights()
    let second = Task { try await source.fetch(newer) }
    try await withTestDeadline(.seconds(15)) {
      for await state in flights { if state.waiters == 2 { return } }
      throw TestWaitFailure.timedOut
    }
    boundary.release.release()
    let a = try await install(first.value, old, store, source)
    await model.restoreMute(a)
    let b = try await install(second.value, newer, store, source)
    await model.restoreMute(b)
    #expect(model.muteValue(b) == true)
    #expect(model.muteSource(b) == .ack)
    #expect(b.conversationMuteReadVersion == a.conversationMuteReadVersion)
    #expect(await boundary.gets == 2)  // seed and the old ordinary flight; the mute reads nothing
    #expect(await s.transport.writes == 1)
  }

  @Test(arguments: [false, true])
  func downloadCheckDoesNotJoinEarlierAllowResponse(_ lateConsumer: Bool) async throws {
    let s = try await PostActionsTestSystem.make()
    defer { s.base.close() }
    let boundary = ReadSnapshotBoundary(s.transport)
    let context = try context(s, boundary)
    let store = TimelineStore(observations: context.observations)
    let reader = TimelineReader(
      store: store, cache: try TimelineFileCache(root: s.base.root),
      source: LiveTimelineDataSource(context: context, catalog: ReviewedTimelineCatalog()),
      permissionSource: LiveTimelineDataSource(
        context: context, catalog: DownloadPermissionCatalog()))
    let query = QueryIdentity(account: s.base.owner.id, timeline: .post, owner: post.postID)
    let seed = try await reader.open(slotID: UUID(), query: query, account: s.base.owner)
    await s.transport.configureVideos(nil)
    _ = try await reader.load(.refresh, binding: seed)
    let media = try #require(try await reader.snapshot(seed).posts[post]?.post.media?.first)
    await s.transport.configureVideos(true)
    await boundary.arm()
    defer { boundary.release.release() }
    let old = try await reader.open(slotID: UUID(), query: query, account: s.base.owner)
    let oldRead = Task { try await reader.load(.refresh, binding: old) }
    _ = try await boundary.entered.next()
    await s.transport.configureVideos(false)
    let checked = TestEvents<Bool>()
    let check = Task {
      do {
        try await reader.readDownloadPermission(post: post, media: media.id, owner: s.base.owner)
        checked.send(
          try await store.mediaProjection(post, owner: s.base.owner)?.post.media?.first?
            .allowDownload == true)
      } catch { checked.send(false) }
    }
    defer { check.cancel() }
    #expect(try await checked.next() == false)
    var later: Task<Bool, any Error>?
    if lateConsumer {
      let binding = try await reader.open(slotID: UUID(), query: query, account: s.base.owner)
      let flights = await context.sender.pipeline.debugReadFlights()
      later = Task { try await reader.load(.refresh, binding: binding) }
      try await withTestDeadline(.seconds(15)) {
        for await state in flights { if state.waiters == 2 { return } }
        throw TestWaitFailure.timedOut
      }
    }
    boundary.release.release()
    _ = try await oldRead.value
    _ = try await later?.value
    #expect(await boundary.gets == 3)
    #expect(
      try await store.mediaProjection(post, owner: s.base.owner)?.post.media?.first?.allowDownload
        == false)
    #expect(await s.transport.writes == 0)
  }

  @Test(arguments: ["settings.json", "SensitiveMediaSettingsQuery"])
  func settingsReadbackDoesNotJoinPreACKResponse(_ path: String) async throws {
    let s = try await PostActionsTestSystem.make()
    defer { s.base.close() }
    let boundary = ReadSnapshotBoundary(s.transport)
    let context = try context(s, boundary)
    let source = LiveSensitiveMediaSettings(
      context: context,
      journal: SensitiveSettingsJournal(
        root: try ApplicationSupportRoot.temporaryForTesting(s.base.root)))
    let written = TestEvents<Void>()
    let acknowledgement = TestSuspension()
    await s.transport.configureAfterWrite {
      written.send(())
      try await acknowledgement.wait()
    }
    let change = Task { await source.change(true, owner: s.base.owner) }
    _ = try await written.next()
    await s.transport.configureFault(path == "settings.json" ? .wrongRead : .notEligible)
    await boundary.arm(path)
    let old = Task { try await source.read(owner: s.base.owner) }
    _ = try await boundary.entered.next()
    await s.transport.configureFault(.none)
    acknowledgement.release()
    try await Task.sleep(for: .milliseconds(150))
    boundary.release.release()
    _ = try await old.value
    let result = await change.value
    // The write's acknowledgement confirms it; the older read cannot stand in for it.
    #expect(result.outcome == .confirmed(.ack))
    #expect(result.value?.displaySensitiveMedia == true)
    #expect(result.value?.canAllow == true)
    #expect(await boundary.gets == 4)  // two-source preflight and the ordinary two-source read
    #expect(try await source.pending(owner: s.base.owner) == nil)
    #expect(await s.transport.writes == 1)
  }

  @Test(arguments: ["detail", "home", "pagination"])
  func ordinaryConsumersKeepCoalescingAndTheirOriginalOrder(_ route: String) async throws {
    let s = try await PostActionsTestSystem.make()
    defer { s.base.close() }
    let query = QueryIdentity(
      account: s.base.owner.id, timeline: route == "detail" ? .post : .home,
      owner: route == "detail" ? post.postID : nil)
    let browser = try #require(s.base.accounts.browserProfile(for: s.base.owner))
    let profile = try #require(ReviewedTimelineCatalog().profile(for: query, browser: browser))
    var timeline = try #require(
      PostActionsTestTransport.detail(
        PostActionsTestTransport.tweet(post.postID, muted: false), id: post.postID
      ).at(["data", "threaded_conversation_with_injections_v2"])?.objectValue)
    var instructions = try #require(timeline["instructions"]?.arrayValue)
    instructions.append(
      .object([
        "type": .string("TimelineAddEntries"),
        "entries": .array([
          .object([
            "entryId": .string("cursor-bottom"), "sortIndex": .string("0"),
            "content": .object([
              "entryType": .string("TimelineTimelineCursor"), "cursorType": .string("Bottom"),
              "value": .string("SYNTHETIC-opaque-next"),
            ]),
          ])
        ]),
      ]))
    timeline["instructions"] = .array(instructions)
    var data = JSONValue.object(timeline)
    for key in profile.normalization.timelinePath.reversed() { data = .object([key: data]) }
    let boundary = ReadSnapshotBoundary(
      s.transport, fixture: try JSONEncoder().encode(JSONValue.object(["data": data])))
    let context = try context(s, boundary)
    let store = TimelineStore(observations: context.observations)
    let source = LiveTimelineDataSource(context: context, catalog: ReviewedTimelineCatalog())
    func begin() async throws -> TimelineLoadTicket {
      let binding = try await store.bind(slotID: UUID(), query: query, account: s.base.owner)
      if route == "pagination" {
        let seed = try await store.begin(.refresh, binding: binding)
        _ = try await install(source.fetch(seed), seed, store, source)
      }
      return try await store.begin(route == "pagination" ? .append : .refresh, binding: binding)
    }
    let a = try await begin()
    let b = try await begin()
    await boundary.arm(profile.endpoint.baseURL.lastPathComponent)
    let first = Task { try await source.fetch(a) }
    _ = try await boundary.entered.next()
    let flights = await context.sender.pipeline.debugReadFlights()
    let second = Task { try await source.fetch(b) }
    try await withTestDeadline(.seconds(15)) {
      for await state in flights { if state.waiters == 2 { return } }
      throw TestWaitFailure.timedOut
    }
    boundary.release.release()
    let rowA = try await install(first.value, a, store, source)
    let rowB = try await install(second.value, b, store, source)
    #expect(rowA.conversationMuteReadVersion == rowB.conversationMuteReadVersion)
    #expect(await boundary.gets == (route == "pagination" ? 3 : 1))
    #expect(await s.transport.writes == 0)
  }

  @Test func muteReadbackDoesNotJoinPreACKDetail() async throws {
    let s = try await PostActionsTestSystem.make()
    defer { s.base.close() }
    await s.transport.configureMuteField(true)
    let boundary = ReadSnapshotBoundary(s.transport)
    let context = try context(s, boundary)
    let written = TestEvents<Void>()
    let acknowledgement = TestSuspension()
    await s.transport.configureAfterWrite {
      written.send(())
      try await acknowledgement.wait()
    }
    let live = LivePostActions(context: context)
    let change = Task {
      await live.change(
        true, post: post,
        conversation: PostIdentity(postID: "SYNTHETIC-conversation"), owner: s.base.owner)
    }
    _ = try await written.next()
    await s.transport.replaceMuteReading(false)
    await boundary.arm()
    let old = Task {
      try await LiveThreadPostVerifier(context: context).detail(post, owner: s.base.owner)
    }
    _ = try await boundary.entered.next()
    await s.transport.replaceMuteReading(true)
    acknowledgement.release()
    try await Task.sleep(for: .milliseconds(150))
    boundary.release.release()
    let oldDetail = try await old.value
    let result = await change.value
    // The acknowledgement confirms the mute; no read follows it to join an older detail.
    #expect(result.outcome == .confirmed(.ack) && result.value == true)
    #expect(oldDetail.conversationMuteObservation != nil)
    #expect(await boundary.gets == 1)
    #expect(await s.transport.writes == 1)
  }
}
