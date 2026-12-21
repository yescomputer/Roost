import Foundation
import RoostApplication
import RoostDomain
import RoostIdentity
import RoostPersistence
import RoostText
import Testing

@testable import RoostUI

/// Scripted timeline source counting every request by direction and cursor so pagination policy
/// tests can verify exact request counts across automatic scrolling, manual continuation,
/// refreshes, local filters, and bookmarks filter scans.
private actor ScriptedPaginationSource: TimelineDataSource {
  struct Response: Sendable {
    var entries: [TimelineEntry] = []
    var posts: [PostPatch] = []
    var bottomCursor: String?
    var clear: Bool = false
  }

  private var refreshResponses: [Response]
  private var appendResponses: [Response]
  private(set) var requests: [(direction: LoadDirection, cursor: String?)] = []

  init(refresh: [Response], append: [Response]) {
    self.refreshResponses = refresh
    self.appendResponses = append
  }

  var appendCount: Int {
    requests.filter { $0.direction == .append }.count
  }

  func enqueueRefresh(_ response: Response) {
    refreshResponses.append(response)
  }

  func enqueueAppend(_ response: Response) {
    appendResponses.append(response)
  }

  func fetch(_ ticket: TimelineLoadTicket) async throws -> TimelineReadDelivery {
    requests.append((ticket.direction, ticket.cursor?.token))
    let response: Response
    switch ticket.direction {
    case .refresh:
      response = refreshResponses.isEmpty ? Response() : refreshResponses.removeFirst()
    case .append:
      response = appendResponses.isEmpty ? Response() : appendResponses.removeFirst()
    default:
      response = Response()
    }
    var instructions: [TimelineInstruction] = []
    if response.clear { instructions.append(.clear) }
    if !response.entries.isEmpty { instructions.append(.add(response.entries)) }
    var cursors: [CursorPosition: FieldInput<TimelineCursor>] = [:]
    if let bottom = response.bottomCursor {
      cursors[.bottom] = .value(TimelineCursor(token: bottom))
    }
    var entities = EntityDelta()
    entities.posts = response.posts
    let batch = NormalizedBatch(
      entities: entities,
      patch: TimelinePatch(
        query: ticket.binding.query, direction: ticket.direction,
        instructions: instructions, cursors: cursors),
      issues: [])
    let lease = RequestLease(
      credential: CredentialRef(
        account: ticket.binding.account, audience: .xWeb, mode: .cookie, revision: 1),
      queryGeneration: ticket.generation)
    return TimelineReadDelivery(batch: batch, lease: lease, receivedAt: Date())
  }

  func validate(_ lease: RequestLease) {}
  func release(_ lease: RequestLease) {}
}

/// Bottom pagination boundaries across `TimelinePageModel`, `TimelineContinuation`, and
/// `LoadedPostFilterScan`.
@MainActor
struct TimelinePaginationTests {
  private let owner = AccountRef(
    id: AccountID(userID: "SYNTHETIC-pagination"), sessionGeneration: 1)

  private func postEntry(
    _ id: String, query: QueryIdentity, text: String = "synthetic body",
    media: [Media] = []
  ) -> (TimelineEntry, PostPatch) {
    let postID = PostIdentity(postID: id)
    var patch = PostPatch(id: postID)
    patch.content = .value(
      .plain(TextDocument(rawText: text, textRevision: "r1", indexUnit: .utf16, entities: [])))
    if !media.isEmpty { patch.media = .value(media) }
    let entry = TimelineEntry(
      id: EntryIdentity(query: query, entryID: "tweet-\(id)"), sortIndex: id,
      content: .item(.post(.present(postID), repost: nil)))
    return (entry, patch)
  }

  private func response(
    _ items: [(TimelineEntry, PostPatch)] = [], bottomCursor: String?, clear: Bool = false
  ) -> ScriptedPaginationSource.Response {
    ScriptedPaginationSource.Response(
      entries: items.map(\.0), posts: items.map(\.1), bottomCursor: bottomCursor, clear: clear)
  }

  private func openModel(
    query: QueryIdentity, source: ScriptedPaginationSource,
    filters: TimelineFilters = .none
  ) async throws -> (TimelinePageModel, URL) {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root), source: source)
    let model = TimelinePageModel()
    model.start(
      query: query, account: owner, reader: reader, refresh: true, sceneActive: true,
      filters: filters, path: NetworkPathState(generation: 1, isSatisfied: true))
    try await waitFor {
      model.phase == .ready && !model.hasActiveLoad && model.jobs.isEmpty
        && model.state?.lastRefresh != nil
    }
    return (model, root)
  }

  private func waitFor(_ condition: @escaping @MainActor () -> Bool) async throws {
    for _ in 0..<300 {
      if condition() { return }
      try await Task.sleep(for: .milliseconds(10))
    }
    try #require(condition())
  }

  private func waitForSettled(_ model: TimelinePageModel, after revision: UInt64) async throws {
    try await waitFor {
      model.jobs.isEmpty && !model.hasActiveLoad
        && model.awaitingCommittedAppendState == nil
        && (model.state?.revision ?? 0) > revision
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func cursorOnlyPagesStopAutoAppendAfterTwoStayManualAndResumeOnContentOrRefresh() async throws {
    let query = TimelineQuery.followingPopular(account: owner.id).cacheKey
    let source = ScriptedPaginationSource(
      refresh: [
        response([postEntry("1", query: query), postEntry("2", query: query)], bottomCursor: "c1"),
        response(
          [postEntry("10", query: query), postEntry("11", query: query)], bottomCursor: "c10",
          clear: true),
      ],
      append: [
        // 1st and 2nd appends (automatic): cursor-only pages, each with a new cursor.
        response(bottomCursor: "c2"),
        response(bottomCursor: "c3"),
        // 3rd append (manual): another cursor-only page.
        response(bottomCursor: "c4"),
        // 4th append (manual): real content restores automatic pagination.
        response([postEntry("3", query: query)], bottomCursor: "c5"),
        // 5th and 6th appends (automatic): one cursor-only page in the middle of a list does not
        // interrupt reading when the next page has content.
        response(bottomCursor: "c6"),
        response([postEntry("4", query: query)], bottomCursor: "c7"),
        // 7th and 8th appends (automatic): two cursor-only pages in a row stop it again.
        response(bottomCursor: "c8"),
        response(bottomCursor: "c9"),
        // 9th append (automatic after refresh): real content.
        response([postEntry("12", query: query)], bottomCursor: "c11"),
      ])
    let (model, root) = try await openModel(query: query, source: source)
    defer {
      _ = model.stop()
      try? FileManager.default.removeItem(at: root)
    }

    func automaticAppend() async throws {
      let revision = model.state?.revision ?? 0
      #expect(model.loadOlderIfAvailable())
      try await waitForSettled(model, after: revision)
    }
    func manualAppend() async throws {
      let revision = model.state?.revision ?? 0
      model.load(.append)
      try await waitForSettled(model, after: revision)
    }

    // One cursor-only page leaves automatic pagination on; the second in a row stops it.
    try await automaticAppend()
    #expect(await source.appendCount == 1)
    #expect(model.state?.noContentPages[.append] == 1)
    #expect(TimelineContinuation.canAutomaticallyAppend(in: model.state))
    try await automaticAppend()
    #expect(await source.appendCount == 2)
    #expect(model.state?.noContentPages[.append] == 2)
    #expect(TimelineContinuation.hasMore(in: model.state))
    #expect(!TimelineContinuation.canAutomaticallyAppend(in: model.state))

    // Further automatic triggers send nothing while the manual button stays available.
    for _ in 0..<5 {
      #expect(!model.loadOlderIfAvailable())
    }
    #expect(await source.appendCount == 2)

    // Manual load sends exactly one request and keeps automatic pagination stopped if still empty.
    try await manualAppend()
    #expect(await source.appendCount == 3)
    #expect(model.state?.noContentPages[.append] == 3)
    #expect(!model.loadOlderIfAvailable())

    // Manual load bringing new content resets the counter and restores automatic pagination.
    try await manualAppend()
    #expect(await source.appendCount == 4)
    #expect(model.state?.noContentPages[.append] == 0)
    #expect(TimelineContinuation.canAutomaticallyAppend(in: model.state))

    // A single cursor-only page followed by content is read through without a manual step.
    try await automaticAppend()
    #expect(model.state?.noContentPages[.append] == 1)
    try await automaticAppend()
    #expect(await source.appendCount == 6)
    #expect(model.state?.noContentPages[.append] == 0)
    #expect(TimelineContinuation.canAutomaticallyAppend(in: model.state))

    // Two cursor-only pages in a row stop automatic pagination again.
    try await automaticAppend()
    try await automaticAppend()
    #expect(await source.appendCount == 8)
    #expect(model.state?.noContentPages[.append] == 2)
    #expect(!model.loadOlderIfAvailable())

    // Refresh resets the counter so automatic pagination works on the new ranking.
    let beforeRefresh = model.state?.revision ?? 0
    await model.refresh(showLatest: true)
    try await waitForSettled(model, after: beforeRefresh)
    #expect(model.state?.noContentPages[.append] == nil)
    #expect(TimelineContinuation.canAutomaticallyAppend(in: model.state))

    try await automaticAppend()
    #expect(await source.appendCount == 9)
    #expect(model.state?.noContentPages[.append] == 0)
  }

  @Test(.timeLimit(.minutes(1)))
  func multiPageContentKeepsAutoPagingAndUnchangedCursorExhaustsImmediately() async throws {
    let query = TimelineQuery.home(account: owner.id, sort: .latest).cacheKey
    let source = ScriptedPaginationSource(
      refresh: [response([postEntry("1", query: query)], bottomCursor: "c1")],
      append: [
        response([postEntry("2", query: query)], bottomCursor: "c2"),
        response([postEntry("3", query: query)], bottomCursor: "c3"),
        response([postEntry("4", query: query)], bottomCursor: "c4"),
        // Empty page with unchanged bottom cursor ends the direction immediately.
        response(bottomCursor: "c4"),
      ])
    let (model, root) = try await openModel(query: query, source: source)
    defer {
      _ = model.stop()
      try? FileManager.default.removeItem(at: root)
    }

    for expectedCount in 1...3 {
      let rev = model.state?.revision ?? 0
      #expect(model.loadOlderIfAvailable())
      try await waitForSettled(model, after: rev)
      #expect(await source.appendCount == expectedCount)
      #expect(model.state?.noContentPages[.append] == 0)
      #expect(TimelineContinuation.canAutomaticallyAppend(in: model.state))
    }

    let beforeEnd = model.state?.revision ?? 0
    #expect(model.loadOlderIfAvailable())
    try await waitForSettled(model, after: beforeEnd)
    #expect(await source.appendCount == 4)
    #expect(model.state?.loads[.append] == .exhausted)
    #expect(!TimelineContinuation.hasMore(in: model.state))
    #expect(!model.loadOlderIfAvailable())

    // Even a manual attempt fails inside TimelineStore without issuing a network request.
    model.load(.append)
    if let task = model.jobs[.append]?.task { await task.value }
    #expect(await source.appendCount == 4)
  }

  @Test(.timeLimit(.minutes(1)))
  func locallyFilteredServerPageDoesNotCountAsNoContent() async throws {
    let query = TimelineQuery.home(account: owner.id, sort: .latest).cacheKey
    let source = ScriptedPaginationSource(
      refresh: [response([postEntry("1", query: query, text: "visible post")], bottomCursor: "c1")],
      append: [
        response([postEntry("2", query: query, text: "muted spoiler")], bottomCursor: "c2"),
        response([postEntry("3", query: query, text: "another visible")], bottomCursor: "c3"),
      ])
    let rule = FilterRule(
      id: "hide-spoiler", order: 0,
      expression: FilterExpression(kind: .keyword, source: "spoiler"), action: .hide)
    let ruleSet = try FilterRuleSet.compile([rule]).get()
    let filters = TimelineFilters(account: owner.id, revision: 1, rules: ruleSet, settled: true)
    let (model, root) = try await openModel(query: query, source: source, filters: filters)
    defer {
      _ = model.stop()
      try? FileManager.default.removeItem(at: root)
    }

    // Server returned a real entry even though the local filter hid it.
    let rev1 = model.state?.revision ?? 0
    #expect(model.loadOlderIfAvailable())
    try await waitForSettled(model, after: rev1)
    #expect(model.rows.count == 1)
    #expect(model.state?.noContentPages[.append] == 0)
    #expect(TimelineContinuation.canAutomaticallyAppend(in: model.state))

    let rev2 = model.state?.revision ?? 0
    #expect(model.loadOlderIfAvailable())
    try await waitForSettled(model, after: rev2)
    #expect(await source.appendCount == 2)
    #expect(model.rows.count == 2)
  }

  @Test(.timeLimit(.minutes(1)))
  func bookmarksFilterScanContinuesPastCursorOnlyPageAndStopsOnStoreExhaustion() async throws {
    let query = QueryIdentity(account: owner.id, timeline: .bookmarks)
    let video = Media(
      id: .remote("SYNTHETIC-video-1"), kind: .video, previewURL: nil, alt: nil, width: nil,
      height: nil, durationMilliseconds: nil, variants: [])
    let photo = Media(
      id: .remote("SYNTHETIC-photo-2"), kind: .image, previewURL: nil, alt: nil, width: nil,
      height: nil, durationMilliseconds: nil, variants: [])
    let source = ScriptedPaginationSource(
      refresh: [response([postEntry("1", query: query, media: [video])], bottomCursor: "bm-1")],
      append: [
        // First older page has no entries yet advances cursor: user-initiated scan continues.
        response(bottomCursor: "bm-2"),
        // Second older page carries a photo match.
        response([postEntry("2", query: query, media: [photo])], bottomCursor: "bm-3"),
        // Third older page repeats cursor: store exhausts and scan finishes.
        response(bottomCursor: "bm-3"),
      ])
    let (model, root) = try await openModel(query: query, source: source)
    defer {
      _ = model.stop()
      try? FileManager.default.removeItem(at: root)
    }

    let filterTask = model.filterLoadedPosts(
      LoadedPostFilter(text: "", media: .photos), settle: .zero)
    await filterTask?.value
    await model.filterScan.round?.value
    #expect(await source.appendCount == 2)
    #expect(model.matchingLocalPostCount == 1)
    #expect(model.filterScan.phase == .idle)

    let linksTask = model.filterLoadedPosts(
      LoadedPostFilter(text: "", media: .links), settle: .zero)
    await linksTask?.value
    await model.filterScan.round?.value
    #expect(await source.appendCount == 3)
    #expect(model.state?.loads[.append] == .exhausted)
    #expect(model.filterScan.phase == .finished)
    #expect(!TimelineContinuation.hasMore(in: model.state))
  }

  @Test(.timeLimit(.minutes(1)))
  func singleBookmarkExhaustsAfterOneEmptySameCursorManualLoad() async throws {
    let query = QueryIdentity(account: owner.id, timeline: .bookmarks)
    let source = ScriptedPaginationSource(
      refresh: [response([postEntry("only-bookmark", query: query)], bottomCursor: "bm-end")],
      append: [response(bottomCursor: "bm-end")])
    let (model, root) = try await openModel(query: query, source: source)
    defer {
      _ = model.stop()
      try? FileManager.default.removeItem(at: root)
    }

    // First screen carries a bottom cursor, so the continuation button is shown initially.
    #expect(TimelineContinuation.hasMore(in: model.state))

    let rev = model.state?.revision ?? 0
    model.load(.append)
    try await waitForSettled(model, after: rev)
    #expect(await source.appendCount == 1)
    #expect(model.state?.loads[.append] == .exhausted)
    #expect(!TimelineContinuation.hasMore(in: model.state))
  }
}
