import Foundation
import ImageIO
import Observation
import RoostApplication
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostNetworking
import RoostPlatform
import RoostProtocol
import RoostTestSupport
import RoostText
import SwiftUI
import Synchronization
import Testing
import UniformTypeIdentifiers

@testable import RoostPersistence
@testable import RoostUI

private actor ControlledTimelineSource: TimelineDataSource {
  private var calls = 0
  func requestCount() -> Int { calls }
  private let starts = AsyncStream<TimelineLoadTicket>.makeStream(
    bufferingPolicy: .bufferingNewest(10))
  private var pending: [UUID: CheckedContinuation<TimelineReadDelivery, any Error>] = [:]
  func started() -> AsyncStream<TimelineLoadTicket> { starts.stream }
  func fetch(_ ticket: TimelineLoadTicket) async throws -> TimelineReadDelivery {
    calls += 1
    return try await withCheckedThrowingContinuation {
      pending[ticket.requestID] = $0
      starts.continuation.yield(ticket)
    }
  }
  func validate(_ lease: RequestLease) throws { try Task.checkCancellation() }
  func complete(
    _ ticket: TimelineLoadTicket, text: String, entryID: String = "fixture-entry",
    replacing: Bool = false
  ) {
    pending.removeValue(forKey: ticket.requestID)?.resume(
      returning: delivery(ticket, text: text, entryID: entryID, replacing: replacing))
  }
  func fail(_ ticket: TimelineLoadTicket, _ error: any Error) {
    pending.removeValue(forKey: ticket.requestID)?.resume(throwing: error)
  }
}
/// Holds complete real projections so tests can release their results in either order.
private actor ControlledTimelineProjector: TimelineProjecting {
  private let real = TimelineProjector()
  private let starts = AsyncStream<UUID>.makeStream(bufferingPolicy: .bufferingNewest(10))
  private var suspended = false
  private var pending: [UUID: CheckedContinuation<Void, Never>] = [:]
  func started() -> AsyncStream<UUID> { starts.stream }
  func pause() { suspended = true }
  func resume(_ id: UUID) { pending.removeValue(forKey: id)?.resume() }
  func project(_ snapshot: TimelineSnapshot, filters: FilterRuleSet) async throws
    -> [TimelineEntryRow]
  {
    let rows = try await real.project(snapshot, filters: filters)
    if suspended {
      let id = UUID()
      await withCheckedContinuation {
        pending[id] = $0
        starts.continuation.yield(id)
      }
    }
    return rows
  }
}

/// Holds the completed CPU work at the delivery boundary, without blocking the main actor.
private actor ControlledTimelinePresentation {
  struct Result: Sendable {
    let id: UUID
    let input: TimelinePresentationInput
    let presentation: TimelinePresentation
  }
  private let starts = AsyncStream<Result>.makeStream(bufferingPolicy: .bufferingNewest(10))
  private var suspended = false
  private var pending: [UUID: CheckedContinuation<Void, Never>] = [:]
  func started() -> AsyncStream<Result> { starts.stream }
  func pause() { suspended = true }
  func pass() { suspended = false }
  func resume(_ id: UUID) { pending.removeValue(forKey: id)?.resume() }
  func prepare(_ input: TimelinePresentationInput) async throws -> TimelinePresentation {
    let value = try await TimelinePresentation.prepare(input)
    if suspended {
      let id = UUID()
      await withCheckedContinuation {
        pending[id] = $0
        starts.continuation.yield(Result(id: id, input: input, presentation: value))
      }
    }
    return value
  }
}

func delivery(
  _ ticket: TimelineLoadTicket, text: String, hidden: Bool = false,
  entryID: String = "fixture-entry", replacing: Bool = false
)
  -> TimelineReadDelivery
{
  let postID = PostIdentity(postID: "fixture-post")
  let userID = UserIdentity(userID: "fixture-user")
  var post = PostPatch(id: postID)
  post.author = .value(userID)
  post.content = .value(
    .plain(TextDocument(rawText: text, textRevision: text, indexUnit: .unicodeScalar)))
  post.counts[.likes] = .value(3)
  post.quote = .value(.unavailable(PostIdentity(postID: "hidden-quote"), reason: "restricted"))
  var user = UserPatch(id: userID, fetchedAt: Date())
  user.name = .value("Fixture author")
  user.username = .value("fixture")
  var entities = EntityDelta()
  entities.posts = [post]
  entities.users = [user]
  entities.postViewers = [
    PostViewerPatch(
      account: ticket.binding.account.id, post: postID, fields: [:],
      visibility: hidden ? .value(.unavailable("restricted")) : .value(.visible))
  ]
  let entry = TimelineEntry(
    id: EntryIdentity(query: ticket.binding.query, entryID: entryID),
    sortIndex: "opaque-sort", content: .item(.post(.present(postID), repost: nil)))
  return TimelineReadDelivery(
    batch: NormalizedBatch(
      entities: entities,
      patch: TimelinePatch(
        query: ticket.binding.query, direction: ticket.direction,
        instructions: (replacing ? [.clear] : []) + [.add([entry])],
        cursors: [.bottom: .value(TimelineCursor(token: "older"))]), issues: []),
    lease: RequestLease(
      credential: CredentialRef(
        account: ticket.binding.account, audience: .xWeb, mode: .cookie, revision: 1),
      queryGeneration: ticket.generation), receivedAt: Date())
}

private actor PreviewImages: ImageLoading {
  func preview(_ request: ImageRequest) -> LoadedImage? { nil }
  func load(_ request: ImageRequest) throws -> LoadedImage { throw ImageLoadError.unavailable }
}

struct TimelineReadingTests {
  @Test(arguments: [TimelineKind.home, .post])
  func corruptConfirmationMetadataRejectsOfflineBodiesAndResetsTheCachePartition(
    timeline: TimelineKind
  )
    async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let original = TimelineStore()
    let cache = try TimelineFileCache(root: root)
    let old = try await seed(original, text: "Old private offline body")
    try await write(original, binding: old, cache: cache)
    try await cache.savePostDeletion(PostIdentity(postID: "fixture-post"), owner: account)
    let journal = try await cache.location(query).deletingLastPathComponent()
      .appendingPathComponent("confirmations.journal")
    try Data("damaged journal".utf8).write(to: journal)
    await cache.close()
    let source = ControlledTimelineSource()
    var starts = await source.started().makeAsyncIterator()
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root), source: source)
    let binding = try await reader.open(
      slotID: UUID(),
      query: QueryIdentity(account: account.id, timeline: timeline, owner: "fixture-post"),
      account: account)
    #expect(try await reader.restore(binding) == .failed)
    #expect(try await reader.snapshot(binding).posts.isEmpty)
    let load = Task { try await reader.loadWithCacheResult(.refresh, binding: binding) }
    let ticket = try #require(await starts.next())
    await source.complete(ticket, text: "Fresh server body", replacing: true)
    // The damaged partition was reset on restore, so the fresh page is saved again.
    #expect(try await load.value == .saved)
    guard
      case .plain(let body) = try await reader.snapshot(binding).posts[
        PostIdentity(postID: "fixture-post")
      ]?.post.content
    else {
      Issue.record("A fresh server read was blocked by offline confirmation metadata")
      return
    }
    #expect(body.rawText == "Fresh server body")
    await reader.close(binding)
  }

  @Test func profileOnboardingTilesAreExcludedFromFreshAndCachedProjections() async throws {
    let store = TimelineStore()
    let profile = QueryIdentity(account: account.id, timeline: .user, owner: account.id.userID)
    let page = try await store.bind(slotID: UUID(), query: profile, account: account)
    let ticket = try await store.begin(.refresh, binding: page)
    let tile = TimelineEntry(
      id: EntryIdentity(query: profile, entryID: "onboarding"), sortIndex: "1",
      content: .item(
        .tile(title: "Turn on notifications", link: URL(string: "https://twitter.com/"))))
    try await store.commit(
      NormalizedBatch(
        entities: EntityDelta(),
        patch: TimelinePatch(
          query: profile,
          direction: .refresh, instructions: [.add([tile])], cursors: [:]), issues: []),
      ticket: ticket,
      lease: RequestLease(
        credential: CredentialRef(account: account, audience: .xWeb, mode: .cookie, revision: 1),
        queryGeneration: ticket.generation))
    #expect(try await TimelineProjector().project(store.snapshot(page)).isEmpty)
    let archive = try await store.archive(page)
    let restored = TimelineStore()
    let other = try await restored.bind(slotID: UUID(), query: profile, account: account)
    try await restored.replay(archive, ticket: restored.beginReplay(other))
    #expect(try await TimelineProjector().project(restored.snapshot(other)).isEmpty)
  }

  @Test(.timeLimit(.minutes(1))) @MainActor
  func cachedOffsetCanRestoreFromAnAlreadyVisibleTopRowWithoutAnotherFrameCallback() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root)
    let writer = TimelineStore()
    let saved = try await seed(writer)
    let anchor = ViewportAnchor(entryID: "fixture-entry", offset: 367)
    try await writer.setViewport(anchor, binding: saved)
    try await write(writer, binding: saved, cache: cache)
    let model = TimelinePageModel()
    model.start(
      query: query, account: account,
      reader: TimelineReader(
        store: TimelineStore(), cache: cache, source: UnconfiguredTimelineDataSource()))
    try await waitFor(model) { model.phase == .ready && !model.rows.isEmpty }
    #expect(model.state?.viewport == anchor)
    let entry = try #require(model.rows.first?.id)
    model.recordFrame(entry, y: 0, renderingID: model.renderingID, contentY: 0)
    #expect(model.visibleContentPosition(entry.entryID) == nil)
    model.visibleEntries([entry], renderingID: model.renderingID)
    let y = try #require(model.visibleContentPosition(entry.entryID))
    let range = try #require(
      ScrollOffsetRange(contentHeight: 1080, visibleHeight: 713))
    #expect(
      range.restoring(
        anchorOffset: anchor.offset, contentY: y, measuredContentHeight: 1080)
        == 367)
    // Identity scrolling moves the visible frame before its scroll callback may arrive.
    model.recordFrame(entry, y: -160, renderingID: model.renderingID, contentY: 0)
    model.recordScrollOffset(-160, renderingID: model.renderingID)
    #expect(model.visibleContentPosition(entry.entryID) == 0)
    #expect(range.restoring(anchorOffset: 367, contentY: 0, measuredContentHeight: 1080) == 367)
    model.stop()
    #expect(model.visibleContentPosition(entry.entryID) == nil)
  }
  @Test(.timeLimit(.minutes(1))) @MainActor
  func typingLoadedPostSearchCannotOvertakeAnInFlightPrivacyProjection() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root)
    let writer = TimelineStore()
    let bookmarks = QueryIdentity(account: account.id, timeline: .bookmarks)
    try await write(writer, binding: try await seed(writer, query: bookmarks), cache: cache)
    let projector = ControlledTimelineProjector()
    var starts = await projector.started().makeAsyncIterator()
    let model = TimelinePageModel(projector: projector)
    model.start(
      query: bookmarks, account: account,
      reader: TimelineReader(
        store: TimelineStore(), cache: cache, source: UnconfiguredTimelineDataSource()))
    try await waitFor(model) { model.acceptedFilterRevision == 0 && !model.rows.isEmpty }
    let hidden = try FilterRuleSet.compile([
      FilterRule(
        id: "hide", order: 0, expression: FilterExpression(kind: .keyword, source: "Cached body"))
    ]).get()
    await projector.pause()
    let pending = try #require(
      model.reproject(
        TimelineFilters(account: account.id, revision: 1, rules: hidden, settled: true)))
    let projection = try #require(await starts.next())
    await model.searchLoadedPosts("cached")?.value
    #expect(!model.localSearchRows.isEmpty)
    #expect(model.acceptedFilterRevision == 0)
    #expect(model.focusedPost(matchingFilterRevision: 1) == nil)
    await projector.resume(projection)
    await pending.value
    #expect(model.acceptedFilterRevision == 1 && model.rows.isEmpty)
    #expect(model.loadedLocalPostCount == 0)
    #expect(LoadedPostSearch.count(model.localSearchRows) == 0)
    model.stop()
  }

  @Test(.timeLimit(.minutes(1)), arguments: [TimelineKind.bookmarks, .community]) @MainActor
  func localSearchUsesOnlyCachedRowsAndPreservesRemoteQueryCursorAndViewport(
    _ timeline: TimelineKind
  )
    async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root)
    let writer = TimelineStore()
    let bookmarks = QueryIdentity(
      account: account.id, timeline: timeline,
      owner: timeline == .community ? "community-one" : nil)
    let saved = try await seed(writer, query: bookmarks, text: "Café 中文")
    try await writer.setViewport(
      ViewportAnchor(entryID: "fixture-entry", offset: 120), binding: saved)
    try await write(writer, binding: saved, cache: cache)
    let source = ControlledTimelineSource()
    let reader = TimelineReader(store: TimelineStore(), cache: cache, source: source)
    let model = TimelinePageModel()
    model.start(query: bookmarks, account: account, reader: reader)
    try await waitFor(model) { model.phase == .ready && !model.rows.isEmpty }
    let original = model.rows
    let entry = try #require(original.first?.id)
    model.visibleEntries([entry], renderingID: model.renderingID)
    model.recordFrame(entry, y: -120, renderingID: model.renderingID)
    model.recordScrollOffset(432, renderingID: model.renderingID)
    #expect(model.state?.viewport?.offset == 120)
    let cursors = model.state?.cursors
    await model.searchLoadedPosts("CAFE fixture 中文")?.value
    #expect(model.matchingLocalPostCount == 1 && model.loadedLocalPostCount == 1)
    #expect(model.rows == original)
    #expect(model.localSearchRows == original)
    await model.searchLoadedPosts("not cached")?.value
    model.recordScrollOffset(0, renderingID: model.renderingID)
    #expect(
      model.rows.isEmpty && model.matchingLocalPostCount == 0 && model.loadedLocalPostCount == 1)
    #expect(model.localSearchRows == original)
    model.visibleEntries([entry], renderingID: model.renderingID)
    model.recordFrame(entry, y: -900, renderingID: model.renderingID)
    model.saveViewport()
    model.loadOlderIfAvailable()
    await Task.yield()
    #expect(await source.requestCount() == 0)
    #expect(model.state?.query == bookmarks && model.state?.cursors == cursors)
    #expect(model.state?.viewport?.offset == 120)
    await model.searchLoadedPosts("")?.value
    #expect(model.rows == original && !model.isSearchingLoadedPosts)
    #expect(model.localSearchRows == original)
    // The local term is not transferred to another page or account session.
    model.stop()
    #expect(model.loadedLocalPostCount == 0 && model.localSearchText.isEmpty)
    #expect(model.localSearchRows.isEmpty)
  }

  @Test func pollPercentagesNeedKnownPositiveTotalsAndDoNotOverflow() {
    func poll(_ first: Int?, _ second: Int?) -> PostPoll {
      PostPoll(
        id: "card://synthetic",
        choices: [
          .init(id: "choice1", label: "Outside", votes: first),
          .init(id: "choice2", label: "Inside", votes: second),
        ])
    }
    for value in [poll(nil, nil), poll(0, 0), poll(2, nil), poll(-1, 2), poll(Int.max, 1)] {
      #expect(PostPollView.fraction(value.choices[0], in: value) == nil)
    }
    let counted = poll(7, 3)
    #expect(PostPollView.fraction(counted.choices[0], in: counted) == 0.7)
    #expect(PostPollView.fraction(counted.choices[1], in: counted) == 0.3)
  }

  @Test func persistedCardDestinationsAreRevalidatedBeforeShowingALink() throws {
    let safe = PostCard(
      kind: .summary, url: try #require(URL(string: "https://example.invalid/page")))
    #expect(PostCardView.destination(safe) == safe.url)
    for value in [
      "javascript:alert(1)", "roost://post?id=1", "https://owner:secret@example.invalid",
    ] {
      let card = PostCard(kind: .summary, url: try #require(URL(string: value)))
      #expect(PostCardView.destination(card) == nil)
    }
  }

  @Test func projectorKeepsCardCaptionAndIdentityThroughUpdates() async throws {
    let store = TimelineStore()
    let projector = TimelineProjector()
    let page = try await seed(store)
    let before = try await projector.project(store.snapshot(page))
    let card = PostCard(
      kind: .summary, url: try #require(URL(string: "https://example.invalid/page")), title: "Title"
    )
    for field in [FieldInput.value(card), .null] {
      let ticket = try await store.begin(.prepend, binding: page)
      let response = delivery(ticket, text: "Cached body")
      var delta = response.batch.entities
      delta.posts[0].card = field
      try await store.commit(
        NormalizedBatch(entities: delta, patch: response.batch.patch, issues: []), ticket: ticket,
        lease: response.lease)
      let rows = try await projector.project(store.snapshot(page))
      #expect(rows.count == before.count && rows.first?.id == before.first?.id)
      guard case .post(let post) = rows.first?.children.first?.content else {
        Issue.record("Missing card's post")
        return
      }
      #expect(String(post.text?.characters ?? AttributedString().characters) == "Cached body")
      #expect(post.card == (field == .null ? nil : card))
    }
  }

  @Test(.timeLimit(.minutes(1))) @MainActor
  func scrollPagingRecoversAfterRefreshRefusalAndKeepsAppendFailuresManual() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let source = ControlledTimelineSource()
    var reads = await source.started().makeAsyncIterator()
    let model = TimelinePageModel()
    model.start(
      query: query, account: account,
      reader: TimelineReader(
        store: TimelineStore(), cache: try TimelineFileCache(root: root), source: source))
    defer { model.stop() }
    await source.complete(try #require(await reads.next()), text: "Initial")
    try await waitFor(model) { model.state?.loads[.refresh] == .idle && !model.rows.isEmpty }
    while !model.loadingDirections.isEmpty {
      try Task.checkCancellation()
      await Task.yield()
    }

    var pagination = TimelinePaginationTrigger()
    model.reload()
    let refresh = try #require(await reads.next())
    // The first bottom sample is refused while a refresh replaces the page.
    let began = pagination.phaseChanged(from: .idle, to: .interacting, nearBottom: true)
    #expect(began)
    if began, model.loadOlderIfAvailable() { pagination.didRequest() }
    #expect(model.loadingDirections == [.refresh])
    await source.complete(refresh, text: "Replacement", replacing: true)
    try await waitFor(model) {
      model.state?.loads[.refresh] == .idle
        && model.state?.lastRefresh?.startedAt == refresh.startedAt
    }
    while !model.loadingDirections.isEmpty {
      try Task.checkCancellation()
      await Task.yield()
    }
    // The gesture ends at the same bottom; no false-to-true transition is needed.
    let ended = pagination.phaseChanged(from: .interacting, to: .idle, nearBottom: true)
    #expect(ended)
    if ended, model.loadOlderIfAvailable() { pagination.didRequest() }
    try #require(model.loadingDirections == [.append])
    let append = try #require(await reads.next())
    #expect(append.direction == .append && append.cursor?.token == "older")
    for _ in 0..<3 { model.loadOlderIfAvailable() }
    #expect(await source.requestCount() == 3)
    await source.fail(append, URLError(.badServerResponse))
    try await waitFor(model) { model.state?.loads[.append] == .failed(.transport) }
    while !model.loadingDirections.isEmpty {
      try Task.checkCancellation()
      await Task.yield()
    }
    for _ in 0..<3 { model.loadOlderIfAvailable() }
    #expect(model.loadingDirections.isEmpty)
    #expect(await source.requestCount() == 3)

    model.load(.append)
    let manual = try #require(await reads.next())
    #expect(manual.direction == .append && manual.cursor == append.cursor)
    await source.complete(manual, text: "Older", entryID: "older-entry")
    try await waitFor(model) { model.state?.loads[.append] == .idle }
    while !model.loadingDirections.isEmpty {
      try Task.checkCancellation()
      await Task.yield()
    }
    // Appending rows can leave the bottom visible. The next gesture still pages.
    let next = pagination.phaseChanged(from: .idle, to: .interacting, nearBottom: true)
    #expect(next)
    if next, model.loadOlderIfAvailable() { pagination.didRequest() }
    try #require(model.loadingDirections == [.append])
    let unchanged = try #require(await reads.next())
    await source.complete(unchanged, text: "Older", entryID: "older-entry")
    try await waitFor(model) { model.state?.loads[.append] == .exhausted }
    while !model.loadingDirections.isEmpty {
      try Task.checkCancellation()
      await Task.yield()
    }
    model.loadOlderIfAvailable()
    #expect(model.loadingDirections.isEmpty)
    #expect(await source.requestCount() == 5)
  }

  /// Rows name recent posts relatively and older ones by date, adding the year only when it
  /// is not the current one; a post dated ahead of the clock still reads as recent.
  @Test func postTimesAreRelativeForAWeekThenDates() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try #require(TimeZone(identifier: "UTC"))
    let now = try #require(
      calendar.date(from: DateComponents(year: 2026, month: 9, day: 27, hour: 12)))
    func style(_ seconds: TimeInterval) -> ReadingDateFormat {
      ReadingDateFormat.style(for: now.addingTimeInterval(-seconds), now: now, calendar: calendar)
    }
    #expect(style(-60) == .relative)
    #expect(style(300) == .relative)
    #expect(style(ReadingDateFormat.relativeWindow - 1) == .relative)
    #expect(style(ReadingDateFormat.relativeWindow) == .monthDay)
    #expect(style(200 * 86_400) == .monthDay)
    #expect(style(300 * 86_400) == .fullDate)
  }

  /// An empty page offers Retry only where reading again can help: not while live updates are
  /// unavailable, and not offline, where the page reads again by itself.
  @Test @MainActor func emptyPagesOfferRetryOnlyWhereReadingAgainCanHelp() {
    for failure in [TimelineFailure.transport, .decoding, .cancelled, .superseded, .verification] {
      #expect(TimelinePageView.canRetry(failure))
    }
    #expect(!TimelinePageView.canRetry(.unavailable))
    #expect(!TimelinePageView.canRetry(.offline))
  }

  @Test(.timeLimit(.minutes(1))) @MainActor
  func delayedPresentationCannotRestoreAnOldSearchOrOverwriteTheLoadedIndex() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root)
    let writer = TimelineStore()
    let bookmarks = QueryIdentity(account: account.id, timeline: .bookmarks)
    try await write(writer, binding: try await seed(writer, query: bookmarks), cache: cache)
    let gate = ControlledTimelinePresentation()
    var results = await gate.started().makeAsyncIterator()
    let model = TimelinePageModel(
      projector: TimelineProjector(),
      prepare: { input in
        try await gate.prepare(input)
      })
    let source = ControlledTimelineSource()
    model.start(
      query: bookmarks, account: account,
      reader: TimelineReader(store: TimelineStore(), cache: cache, source: source))
    try await waitFor(model) { model.acceptedFilterRevision == 0 && !model.rows.isEmpty }
    await gate.pause()
    let old = try #require(model.searchLoadedPosts("cached"))
    let oldResult = try #require(await results.next())
    let current = try #require(model.searchLoadedPosts("does not match"))
    let currentResult = try #require(await results.next())
    #expect(oldResult.presentation.matchingPostCount == 1)
    #expect(currentResult.presentation.matchingPostCount == 0)
    // Main-actor input and keyboard events remain available while results are held.
    model.moveFocus(by: 1)
    #expect(model.focusedPost != nil && model.localSearchText == "does not match")
    await gate.pass()
    await gate.resume(currentResult.id)
    await current.value
    await gate.resume(oldResult.id)
    await old.value
    #expect(model.localSearchText == "does not match" && model.rows.isEmpty)
    #expect(model.matchingLocalPostCount == 0 && model.loadedLocalPostCount == 1)
    #expect(model.localSearchRows.count == 1 && model.focusedPost == nil)
    #expect(model.acceptedFilterRevision == 0)
    #expect(await source.requestCount() == 0)
    model.stop()
  }

  @Test(.timeLimit(.minutes(1))) @MainActor
  func changedReadingPreferencesRebaseADelayedFilterPresentation() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root)
    let writer = TimelineStore()
    try await write(writer, binding: try await seed(writer), cache: cache)
    let gate = ControlledTimelinePresentation()
    var results = await gate.started().makeAsyncIterator()
    let model = TimelinePageModel(
      projector: TimelineProjector(),
      prepare: { input in
        try await gate.prepare(input)
      })
    model.start(
      query: query, account: account,
      reader: TimelineReader(
        store: TimelineStore(), cache: cache, source: UnconfiguredTimelineDataSource()))
    try await waitFor(model) { model.acceptedFilterRevision == 0 && !model.rows.isEmpty }
    await gate.pause()
    let pending = try #require(
      model.reproject(
        TimelineFilters(account: account.id, revision: 1, rules: .empty, settled: true)))
    let old = try #require(await results.next())
    let preferences = ReadingProjectionOptions(hideRecommendedFollows: false, deduplicate: true)
    let preferenceTask = try #require(model.applyReadingProjection(preferences))
    let changed = try #require(await results.next())
    #expect(changed.input.options == preferences && old.input.options != preferences)
    await gate.pass()
    await gate.resume(changed.id)
    await preferenceTask.value
    await gate.resume(old.id)
    await pending.value
    #expect(model.acceptedFilterRevision == 1 && model.rows.count == 1)
    #expect(model.focusedPost(matchingFilterRevision: 0) == nil)
    // A following local result still uses the current options and the accepted rule revision.
    await gate.pause()
    let next = try #require(model.applyReadingProjection(.init(deduplicate: true)))
    let nextResult = try #require(await results.next())
    #expect(nextResult.input.options.hideRecommendedFollows)
    #expect(nextResult.input.previousRows == model.rows)
    await gate.pass()
    await gate.resume(nextResult.id)
    await next.value
    #expect(model.acceptedFilterRevision == 1)
    model.stop()
  }

  @Test(.timeLimit(.minutes(1))) @MainActor
  func dismissedNewPostsNoticeIsNotRestoredByADelayedPresentation() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let source = ControlledTimelineSource()
    var reads = await source.started().makeAsyncIterator()
    let gate = ControlledTimelinePresentation()
    var results = await gate.started().makeAsyncIterator()
    let model = TimelinePageModel(
      projector: TimelineProjector(),
      prepare: { input in
        try await gate.prepare(input)
      })
    model.start(
      query: query, account: account,
      reader: TimelineReader(
        store: TimelineStore(), cache: try TimelineFileCache(root: root), source: source))
    await source.complete(try #require(await reads.next()), text: "Initial")
    try await waitFor(model) { !model.rows.isEmpty }
    model.reload()
    await source.complete(try #require(await reads.next()), text: "Second", entryID: "second")
    try await waitFor(model) { model.hasNewPosts }
    await gate.pause()
    let pending = try #require(model.applyReadingProjection(.init(deduplicate: true)))
    let old = try #require(await results.next())
    #expect(!old.presentation.newPostEntries.isEmpty)
    model.clearNewPostNotice()
    #expect(!model.hasNewPosts)
    await gate.pass()
    await gate.resume(old.id)
    await pending.value
    #expect(!model.hasNewPosts && model.rows.count == 1)
    await model.applyReadingProjection(.init())?.value
    #expect(model.rows.count == 2 && !model.hasNewPosts)
    // A genuinely later read may establish a new prefix again.
    model.reload()
    await source.complete(try #require(await reads.next()), text: "Third", entryID: "third")
    try await waitFor(model) { model.rows.first?.id.entryID == "third" }
    #expect(model.hasNewPosts)
    model.stop()
  }

  @Test(.timeLimit(.minutes(1))) @MainActor
  func stoppedPageRejectsPreparedRowsEvenWhenReopenedUnderTheSameQuery() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root)
    let writer = TimelineStore()
    try await write(writer, binding: try await seed(writer), cache: cache)
    let gate = ControlledTimelinePresentation()
    var results = await gate.started().makeAsyncIterator()
    let model = TimelinePageModel(
      projector: TimelineProjector(),
      prepare: { input in
        try await gate.prepare(input)
      })
    let reader = TimelineReader(
      store: TimelineStore(), cache: cache, source: UnconfiguredTimelineDataSource())
    model.start(query: query, account: account, reader: reader)
    try await waitFor(model) { model.acceptedFilterRevision == 0 && !model.rows.isEmpty }
    await gate.pause()
    let pending = try #require(
      model.reproject(
        TimelineFilters(account: account.id, revision: 1, rules: .empty, settled: true)))
    let old = try #require(await results.next())
    let oldRendering = model.renderingID
    model.stop()
    await gate.pass()
    model.start(query: query, account: account, reader: reader)
    try await waitFor(model) { model.acceptedFilterRevision == 0 && !model.rows.isEmpty }
    let current = model.rows
    await gate.resume(old.id)
    await pending.value
    #expect(model.renderingID != oldRendering && model.acceptedFilterRevision == 0)
    #expect(model.rows == current && model.state?.query == query)
    #expect(!model.hasNewPosts && model.owns(query: query, account: account))
    model.stop()
  }

  @Test(.timeLimit(.minutes(1)), arguments: [false, true]) @MainActor
  func preparedOldFilterResultCannotInstallBeforeOrAfterTheCurrentResult(scopedKeywords: Bool)
    async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root)
    let writer = TimelineStore()
    try await write(writer, binding: try await seed(writer), cache: cache)
    let gate = ControlledTimelinePresentation()
    var results = await gate.started().makeAsyncIterator()
    let model = TimelinePageModel(
      projector: TimelineProjector(),
      prepare: { input in
        try await gate.prepare(input)
      })
    model.start(
      query: query, account: account,
      reader: TimelineReader(
        store: TimelineStore(), cache: cache, source: UnconfiguredTimelineDataSource()))
    try await waitFor(model) { model.acceptedFilterRevision == 0 && !model.rows.isEmpty }
    let hidden = try FilterRuleSet.compile([
      FilterRule(
        id: "hide", order: 0, expression: FilterExpression(kind: .keyword, source: "Cached body"))
    ]).get()
    let hiddenKeywords = try KeywordFilterList(text: "Cached body").makeMatcher()
    func filters(_ revision: UInt64, _ rules: FilterRuleSet) -> TimelineFilters {
      TimelineFilters(
        account: account.id, revision: revision, rules: scopedKeywords ? .empty : rules,
        settled: true,
        feedKeywords: scopedKeywords && !rules.isEmpty ? hiddenKeywords : .empty)
    }
    await gate.pause()
    let old = try #require(model.reproject(filters(1, .empty)))
    let first = try #require(await results.next())
    let current = try #require(model.reproject(filters(2, hidden)))
    let second = try #require(await results.next())
    await gate.resume(first.id)
    await old.value
    #expect(model.acceptedFilterRevision == 0 && model.rows.count == 1)
    await gate.resume(second.id)
    await current.value
    #expect(model.acceptedFilterRevision == 2 && model.rows.isEmpty)
    let late = try #require(model.reproject(filters(3, hidden)))
    let third = try #require(await results.next())
    let latest = try #require(model.reproject(filters(4, .empty)))
    let fourth = try #require(await results.next())
    await gate.resume(fourth.id)
    await latest.value
    await gate.resume(third.id)
    await late.value
    #expect(model.acceptedFilterRevision == 4 && model.rows.count == 1)
    #expect(model.containsPost && model.matchingLocalPostCount == 1)
    model.stop()
  }

  @Test(.timeLimit(.minutes(1))) @MainActor
  func keyboardChangesDuringPreparationSurviveAndUnchangedRowsDoNotNotifyObservers() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let source = ControlledTimelineSource()
    var reads = await source.started().makeAsyncIterator()
    let gate = ControlledTimelinePresentation()
    var results = await gate.started().makeAsyncIterator()
    let model = TimelinePageModel(
      projector: TimelineProjector(),
      prepare: { input in
        try await gate.prepare(input)
      })
    model.start(
      query: query, account: account,
      reader: TimelineReader(
        store: TimelineStore(), cache: try TimelineFileCache(root: root), source: source))
    await source.complete(try #require(await reads.next()), text: "First")
    try await waitFor(model) { !model.rows.isEmpty }
    model.reload()
    await source.complete(try #require(await reads.next()), text: "Second", entryID: "second")
    try await waitFor(model) { model.rows.count == 2 }
    model.moveFocus(by: 1)
    #expect(model.focus.entry == model.rows[0].id)
    let changes = AsyncStream<Void>.makeStream()
    withObservationTracking {
      _ = model.rows
      _ = model.localSearchRows
    } onChange: {
      changes.continuation.yield(())
    }
    await gate.pause()
    let pending = try #require(
      model.reproject(
        TimelineFilters(account: account.id, revision: 1, rules: .empty, settled: true)))
    let held = try #require(await results.next())
    #expect(!held.presentation.rowsChanged && !held.presentation.localRowsChanged)
    model.moveFocus(by: 1)
    let selected = model.focus.entry
    #expect(selected == model.rows[1].id)
    await gate.resume(held.id)
    await pending.value
    #expect(model.focus.entry == selected)
    #expect(
      model.focusedPost(matchingFilterRevision: 1)?.id == PostIdentity(postID: "fixture-post"))
    #expect(model.focusedRoute == .post(PostIdentity(postID: "fixture-post")))
    changes.continuation.finish()
    var notifications = 0
    for await _ in changes.stream { notifications += 1 }
    #expect(notifications == 0)
    // The indexed shortcut target must still invalidate when its row body changes.
    let postChanges = AsyncStream<Void>.makeStream()
    withObservationTracking {
      _ = model.focusedPost?.text
    } onChange: {
      postChanges.continuation.yield(())
    }
    await gate.pass()
    model.reload()
    await source.complete(try #require(await reads.next()), text: "Updated focused body")
    try await waitFor(model) {
      model.focusedPost?.text.map { String($0.characters) } == "Updated focused body"
    }
    #expect(model.focus.entry == selected)
    postChanges.continuation.finish()
    var postNotifications = 0
    for await _ in postChanges.stream { postNotifications += 1 }
    #expect(postNotifications == 1)
    model.stop()
  }

  @Test(.timeLimit(.minutes(1))) @MainActor
  func scrollingUpdatesOnlyMemoryAndIdleSavesTheLatestInsetAdjustedAnchorOnce() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let writes = Mutex(0)
    let cache = try TimelineFileCache(
      root: root, policy: .standard,
      writer: AtomicCacheFile(stage: { data, url in
        writes.withLock { $0 += 1 }
        try AtomicCacheFile.writeStage(data, url, synchronize: nil)
      }))
    let store = TimelineStore()
    let source = ControlledTimelineSource()
    var reads = await source.started().makeAsyncIterator()
    let reader = TimelineReader(store: store, cache: cache, source: source)
    let model = TimelinePageModel()
    model.start(query: query, account: account, reader: reader)
    let first = try #require(await reads.next())
    await source.complete(first, text: "Scrolling fixture")
    try await waitFor(model) { model.cacheState == .fresh && !model.rows.isEmpty }
    let entry = try #require(model.rows.first?.id)
    let rendering = model.renderingID
    let before = writes.withLock { $0 }
    let submissions = model.viewportSubmissionCount
    model.visibleEntries([entry], renderingID: rendering)
    model.recordContentPosition(entry, y: 100, renderingID: rendering)
    for frame in 0..<1200 {
      model.recordScrollOffset(
        Double(frame) + 56, renderingID: rendering, normalizedOffset: Double(frame) + 100)
      model.visibleEntries([entry], renderingID: rendering)
    }
    // The real ownership sequence stays unchanged through 1,200 frame callbacks.
    #expect(model.viewportSubmissionCount == submissions)
    #expect(try await store.viewport(first.binding) == nil)
    #expect(writes.withLock { $0 } == before)
    #expect(model.currentViewport == ViewportAnchor(entryID: entry.entryID, offset: 1199))
    var saved: Task<Void, Never>?
    for offset in 1200..<1210 {
      model.recordScrollOffset(
        Double(offset) + 56, renderingID: rendering, normalizedOffset: Double(offset) + 100)
      saved = model.saveViewport()
    }
    await saved?.value
    #expect(model.viewportSubmissionCount == submissions + 10)
    let final = ViewportAnchor(entryID: entry.entryID, offset: 1209)
    #expect(try await store.viewport(first.binding) == final)
    #expect(writes.withLock { $0 } == before + 1)
    await model.stop()?.value
    await cache.close()
    let cold = try TimelineFileCache(root: root)
    if case .hit(let archive, _) = try await cold.read(query: query, owner: account) {
      #expect(archive.viewport == final)
    } else {
      Issue.record("Saved viewport did not restore from a cold cache")
    }
  }

  @Test(.timeLimit(.minutes(1))) @MainActor
  func loadingAndClosingUseTheCurrentAnchorWithoutAnIdleCallback() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root)
    let store = TimelineStore()
    let source = ControlledTimelineSource()
    var reads = await source.started().makeAsyncIterator()
    let reader = TimelineReader(store: store, cache: cache, source: source)
    let model = TimelinePageModel()
    model.start(query: query, account: account, reader: reader)
    let first = try #require(await reads.next())
    await source.complete(first, text: "Initial")
    try await waitFor(model) { model.cacheState == .fresh && !model.rows.isEmpty }
    let entry = try #require(model.rows.first?.id)
    let rendering = model.renderingID
    model.visibleEntries([entry], renderingID: rendering)
    model.recordContentPosition(entry, y: 420, renderingID: rendering)
    model.recordScrollOffset(581, renderingID: rendering, normalizedOffset: 625)
    model.load(.append)
    let append = try #require(await reads.next())
    #expect(
      try await store.viewport(first.binding)
        == ViewportAnchor(
          entryID: entry.entryID, offset: 205))
    await source.complete(append, text: "Updated")
    try await waitFor(model) { model.loadingDirections.isEmpty }
    model.recordScrollOffset(800, renderingID: rendering, normalizedOffset: 844)
    model.recordContentPosition(entry, y: 444, renderingID: rendering)
    // Nonfinite or stale geometry cannot displace the current measurement.
    model.recordScrollOffset(.nan, renderingID: rendering, normalizedOffset: .infinity)
    model.recordContentPosition(entry, y: .nan, renderingID: rendering)
    model.recordContentPosition(entry, y: 9999, renderingID: UUID())
    #expect(model.currentViewport == ViewportAnchor(entryID: entry.entryID, offset: 400))
    await model.stop()?.value
    await cache.close()
    let cold = try TimelineFileCache(root: root)
    if case .hit(let archive, _) = try await cold.read(query: query, owner: account) {
      #expect(archive.viewport == ViewportAnchor(entryID: entry.entryID, offset: 400))
    } else {
      Issue.record("Close did not retain the final viewport")
    }
    #expect(model.currentViewport == nil)
  }

  @Test(.timeLimit(.minutes(1))) @MainActor
  func galleryRetainsViewportThroughRotationAndNewContent() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root)
    let store = TimelineStore()
    let source = ControlledTimelineSource()
    var reads = await source.started().makeAsyncIterator()
    let reader = TimelineReader(store: store, cache: cache, source: source)
    let model = TimelinePageModel()
    model.start(query: query, account: account, reader: reader)
    let first = try #require(await reads.next())
    await source.complete(first, text: "Initial")
    try await waitFor(model) { model.cacheState == .fresh && !model.rows.isEmpty }
    let entry = try #require(model.rows.first?.id)
    let generation = model.renderingID
    model.visibleEntries([entry], renderingID: generation)
    model.recordContentPosition(entry, y: 420, renderingID: generation)
    model.recordScrollOffset(581, renderingID: generation, normalizedOffset: 625)
    let expected = ViewportAnchor(entryID: entry.entryID, offset: 205)
    model.retainViewport(renderingID: generation)
    // The covered feed is laid out in landscape and receives another page.
    model.recordContentPosition(entry, y: 140, renderingID: generation)
    model.recordScrollOffset(60, renderingID: generation, normalizedOffset: 80)
    model.visibleEntries([], renderingID: generation)
    model.retainViewport(renderingID: generation)
    model.load(.append)
    let next = try #require(await reads.next())
    #expect(try await store.viewport(first.binding) == expected)
    await source.complete(next, text: "Another post", entryID: "next-entry")
    try await waitFor(model) { model.loadingDirections.isEmpty }
    #expect(model.currentViewport == expected)
    #expect(model.isVisible(entry.entryID))
    #expect(model.releaseViewport(renderingID: UUID()) == nil)
    #expect(model.currentViewport == expected)
    #expect(model.releaseViewport(renderingID: generation) == expected)
    model.recordContentPosition(entry, y: 420, renderingID: generation)
    model.recordScrollOffset(581, renderingID: generation, normalizedOffset: 625)
    #expect(model.currentViewport == expected)
    await model.stop()?.value
  }

  @Test(.timeLimit(.minutes(1))) @MainActor
  func closingCoveredPagePersistsOriginalViewportAndRetiresItsRestore() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root)
    let store = TimelineStore()
    let source = ControlledTimelineSource()
    var reads = await source.started().makeAsyncIterator()
    let reader = TimelineReader(store: store, cache: cache, source: source)
    let model = TimelinePageModel()
    model.start(query: query, account: account, reader: reader)
    let first = try #require(await reads.next())
    await source.complete(first, text: "Initial")
    try await waitFor(model) { model.cacheState == .fresh && !model.rows.isEmpty }
    let entry = try #require(model.rows.first?.id)
    let generation = model.renderingID
    let expected = ViewportAnchor(entryID: entry.entryID, offset: 180)
    model.visibleEntries([entry], renderingID: generation)
    model.recordContentPosition(entry, y: 200, renderingID: generation)
    model.recordScrollOffset(380, renderingID: generation, normalizedOffset: 380)
    model.retainViewport(renderingID: generation)
    model.recordContentPosition(entry, y: 800, renderingID: generation)
    model.recordScrollOffset(900, renderingID: generation, normalizedOffset: 950)
    await model.stop()?.value
    guard case .hit(let archive, _) = try await cache.read(query: query, owner: account) else {
      Issue.record("Covered page did not save its viewport")
      return
    }
    #expect(archive.viewport == expected)
    #expect(!model.isViewportRetained)
    #expect(model.releaseViewport(renderingID: generation) == nil)
    #expect(model.currentViewport == nil)
  }

  private let account = AccountRef(id: AccountID(userID: "fixture-account"), sessionGeneration: 1)
  private var query: QueryIdentity { QueryIdentity(account: account.id, timeline: .home) }
  private func seed(
    _ store: TimelineStore, query: QueryIdentity? = nil, text: String = "Cached body",
    hidden: Bool = false, fetchedAt: Date = Date()
  ) async throws -> TimelineBinding {
    let binding = try await store.bind(slotID: UUID(), query: query ?? self.query, account: account)
    let ticket = try await store.begin(.refresh, binding: binding)
    let response = delivery(ticket, text: text, hidden: hidden)
    try await store.commit(response.batch, ticket: ticket, lease: response.lease, now: fetchedAt)
    return binding
  }
  private func write(_ store: TimelineStore, binding: TimelineBinding, cache: TimelineFileCache)
    async throws
  {
    let ticket = try await cache.prepareWrite(query: binding.query, owner: binding.account)
    try await cache.write(store.archive(binding), ticket: ticket)
  }
  @MainActor private func waitFor(_ model: TimelinePageModel, predicate: @MainActor () -> Bool)
    async throws
  {
    while !predicate() {
      try Task.checkCancellation()
      let pair = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
      withObservationTracking {
        _ = model.rows
        _ = model.loadingDirections
        _ = model.state
        _ = model.phase
        _ = model.cacheState
        _ = model.acceptedFilterRevision
        _ = model.hasNewPosts
      } onChange: {
        pair.continuation.yield(())
        pair.continuation.finish()
      }
      for await _ in pair.stream { break }
    }
  }

  @Test(.timeLimit(.minutes(1))) @MainActor
  func cancelledVerificationWaitsForAnExplicitRetryAcrossRepeatedReturns() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let source = ControlledTimelineSource()
    var iterator = await source.started().makeAsyncIterator()
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root), source: source)
    let model = TimelinePageModel(refreshGate: TimelineRefreshGate(minimumAge: 0))
    model.start(query: query, account: account, reader: reader)
    let initial = try #require(await iterator.next())
    await source.complete(initial, text: "Cached page before verification")
    try await waitFor(model) { !model.rows.isEmpty }
    while !model.loadingDirections.isEmpty {
      try Task.checkCancellation()
      await Task.yield()
    }
    let rendering = model.renderingID
    for _ in 0..<2 {
      model.load(.refresh)
      let retry = try #require(await iterator.next())
      model.sceneActivity(false, renderingID: rendering)
      await source.fail(retry, ChallengeFailure(outcome: .cancelled))
      try await waitFor(model) { model.state?.loads[.refresh] == .failed(.verification) }
      while !model.loadingDirections.isEmpty {
        try Task.checkCancellation()
        await Task.yield()
      }
      for generation: UInt64 in 1...4 {
        model.sceneActivity(true, renderingID: rendering)
        model.refreshIfOlder(than: TimelineRefreshGate(minimumAge: 0))
        model.networkPath(
          NetworkPathState(generation: generation, isSatisfied: true), renderingID: rendering)
        #expect(model.loadingDirections.isEmpty)
        #expect(!model.rows.isEmpty)
        model.sceneActivity(false, renderingID: rendering)
      }
      model.sceneActivity(true, renderingID: rendering)
    }
    model.load(.refresh)
    let completed = try #require(await iterator.next())
    await source.complete(completed, text: "Verified page")
    try await waitFor(model) { model.state?.loads[.refresh] == .idle }
    while !model.loadingDirections.isEmpty {
      try Task.checkCancellation()
      await Task.yield()
    }
    model.sceneActivity(false, renderingID: rendering)
    model.sceneActivity(true, renderingID: rendering)
    let ordinary = try #require(await iterator.next())
    await source.complete(ordinary, text: "Ordinary stale return")
    try await waitFor(model) { model.state?.loads[.refresh] == .idle }
    model.stop()
  }

  @Test func promotionalPromptsDisappearWithoutHidingUnknownOrUnavailablePosts() async throws {
    let store = TimelineStore()
    let binding = try await seed(store)
    let ticket = try await store.begin(.refresh, binding: binding)
    let response = delivery(ticket, text: "Actual post")
    let prompt = TimelineEntry(
      id: EntryIdentity(query: query, entryID: "prompt"), sortIndex: "3",
      content: .item(.unknown(rawType: "TimelineMessagePrompt", link: nil)))
    let unknown = TimelineEntry(
      id: EntryIdentity(query: query, entryID: "unknown"), sortIndex: "2",
      content: .item(.unknown(rawType: "FutureReadableType", link: nil)))
    let gone = TimelineEntry(
      id: EntryIdentity(query: query, entryID: "gone"), sortIndex: "1",
      content: .item(.post(.unavailable(PostIdentity(postID: "gone"), reason: nil), repost: nil)))
    try await store.commit(
      NormalizedBatch(
        entities: EntityDelta(),
        patch: TimelinePatch(
          query: query, direction: .refresh,
          instructions: [.clear, .add([prompt, unknown, gone])], cursors: [:]), issues: []),
      ticket: ticket, lease: response.lease)
    let rows = try await TimelineProjector().project(store.snapshot(binding))
    #expect(rows.map(\.id.entryID) == ["unknown", "gone"])
  }

  @Test(.timeLimit(.minutes(1)), arguments: [false, true]) @MainActor
  func successfulReadSeparatesCacheLimitsFromStorageFailureAndClearsWarningAfterSaving(
    blockDirectory: Bool
  ) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let policy = TimelineCachePolicy(
      readFreshness: 300, retention: 3600, cleanupInterval: 3600,
      byteCapacity: 100_000, maximumEntryBytes: 10_000, memoryEntries: 0)
    let cache = try TimelineFileCache(root: root, policy: policy)
    let blocker = root.appendingPathComponent("roost-timelines-v1")
    if blockDirectory {
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      #expect(FileManager.default.createFile(atPath: blocker.path, contents: Data()))
    } else {
      let previous = TimelineStore()
      try await write(
        previous, binding: try await seed(previous, text: "Earlier offline body"), cache: cache)
    }
    let source = ControlledTimelineSource()
    var starts = await source.started().makeAsyncIterator()
    let model = TimelinePageModel()
    model.start(
      query: query, account: account,
      reader: TimelineReader(store: TimelineStore(), cache: cache, source: source))
    if !blockDirectory {
      try await waitFor(model) { model.phase == .ready && !model.rows.isEmpty }
      model.load(.refresh)
    }
    let first = try #require(await starts.next())
    let text =
      blockDirectory ? "Readable online" : String(repeating: "Readable online ", count: 2000)
    await source.complete(first, text: text, replacing: true)
    try await waitFor(model) {
      guard case .post(let row) = model.rows.first?.children.first?.content else { return false }
      return model.loadingDirections.isEmpty && model.cacheWriteFailed
        && row.text.map { String($0.characters) } == text
    }
    #expect(model.phase == .ready && model.state?.fetchedAt != nil)
    #expect(model.cacheSaveResult == (blockDirectory ? .failed : .oversized))
    guard case .post(let current) = model.rows.first?.children.first?.content else {
      Issue.record("Successful online body missing after cache failure")
      return
    }
    #expect(current.text.map { String($0.characters) } == text)
    if blockDirectory {
      try FileManager.default.removeItem(at: blocker)
    } else {
      guard case .hit(let previous, _) = try await cache.read(query: query, owner: account),
        case .plain(let body) = previous.posts.first?.post.content
      else {
        Issue.record("Prior offline body was not retained")
        return
      }
      #expect(body.rawText == "Earlier offline body")
    }
    model.load(.refresh)
    let next = try #require(await starts.next())
    await source.complete(next, text: "New smaller offline body", replacing: true)
    try await waitFor(model) {
      guard case .post(let row) = model.rows.first?.children.first?.content else { return false }
      return model.loadingDirections.isEmpty && model.cacheSaveResult == .saved
        && row.text.map { String($0.characters) } == "New smaller offline body"
    }
    #expect(!model.cacheWriteFailed)
    guard case .post(let current) = model.rows.first?.children.first?.content else {
      Issue.record("New smaller body missing after successful save")
      return
    }
    #expect(current.text.map { String($0.characters) } == "New smaller offline body")
    await model.stop()?.value
    await cache.close()
    let reopened = try TimelineFileCache(root: root, policy: policy)
    if case .hit(let saved, _) = try await reopened.read(query: query, owner: account),
      case .plain(let body) = saved.posts.first?.post.content
    {
      #expect(body.rawText == "New smaller offline body")
    } else {
      Issue.record("New successful offline body was not saved")
    }
  }

  @Test func unavailableLiveSourcePreservesRestoredContentAndClosingKeepsNewerFile() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let original = TimelineStore()
    let cache = try TimelineFileCache(root: root)
    let old = try await seed(original)
    try await write(original, binding: old, cache: cache)
    let store = TimelineStore()
    let reader = TimelineReader(
      store: store, cache: cache, source: UnconfiguredTimelineDataSource())
    let binding = try await reader.open(slotID: UUID(), query: query, account: account)
    #expect(try await reader.restore(binding) == .fresh)
    await #expect(throws: TimelineReadError.self) {
      try await reader.load(.refresh, binding: binding)
    }
    #expect(try await store.snapshot(binding).state.entries.count == 1)
    #expect(try await store.snapshot(binding).state.loads[.refresh] == .failed(.unavailable))
    let latest = try await seed(original, text: "Newer cache body")
    try await write(original, binding: latest, cache: cache)
    await reader.close(binding)
    guard case .hit(let result, _) = try await cache.read(query: query, owner: account) else {
      Issue.record("Missing latest cache")
      return
    }
    guard case .plain(let text) = result.posts.first?.post.content else {
      Issue.record("Missing body")
      return
    }
    #expect(text.rawText == "Newer cache body")
    await #expect(throws: OwnershipError.self) { try await store.snapshot(binding) }
  }

  @Test func coldDetailAndProfileResolveFromOnlyTheCapturedAccountSnapshots() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let original = TimelineStore()
    let cache = try TimelineFileCache(root: root)
    let page = try await seed(original)
    try await write(original, binding: page, cache: cache)
    let cold = TimelineStore()
    let reader = TimelineReader(store: cold, cache: cache, source: UnconfiguredTimelineDataSource())
    let detailQuery = QueryIdentity(account: account.id, timeline: .post, owner: "fixture-post")
    let detail = try await reader.open(slotID: UUID(), query: detailQuery, account: account)
    #expect(try await reader.restore(detail) == .entityOnly)
    #expect(try await cold.snapshot(detail).state.entries.first?.id.entryID == "local-detail")
    let userQuery = QueryIdentity(account: account.id, timeline: .userName, owner: "fixture")
    let profile = try await reader.open(slotID: UUID(), query: userQuery, account: account)
    #expect(try await reader.restore(profile) == .entityOnly)
    let other = AccountRef(id: AccountID(userID: "other"), sessionGeneration: 1)
    let otherQuery = QueryIdentity(account: other.id, timeline: .post, owner: "fixture-post")
    let privatePage = try await reader.open(slotID: UUID(), query: otherQuery, account: other)
    #expect(try await reader.restore(privatePage) == .missing)
    #expect(try await cold.snapshot(privatePage).posts.isEmpty)
  }

  @Test func viewportUpdatesDoNotSupersedePendingContentOrChangeItsFreshness() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root)
    let store = TimelineStore()
    let first = try await seed(store)
    try await write(store, binding: first, cache: cache)
    let next = try await seed(store, text: "Newest content")
    let archive = try await store.archive(next)
    let ticket = try await cache.prepareWrite(query: query, owner: account)
    let anchor = ViewportAnchor(entryID: "fixture-entry", offset: 37)
    try await cache.updateViewport(anchor, query: query, owner: account)
    try await cache.write(archive, ticket: ticket)
    guard case .hit(let result, _) = try await cache.read(query: query, owner: account) else {
      Issue.record("Missing content")
      return
    }
    #expect(result.viewport == anchor)
    #expect(result.fetchedAt == archive.fetchedAt)
  }

  @Test @MainActor func test_MODEL_07_sameIDCountChangesReachTheOneRowAndStaleTranslationsHide()
    async throws
  {
    let store = TimelineStore()
    let projector = TimelineProjector()
    let page = try await seed(store)
    let before = try await projector.project(store.snapshot(page))
    guard case .post(let first) = before.first?.children.first?.content else {
      Issue.record("Missing row")
      return
    }
    #expect(first.counts[.likes] == 3)
    // The same post arrives again with one more like: still one row with the same identity,
    // but a different value, so the list redraws it.
    let update = try await store.begin(.prepend, binding: page)
    let response = delivery(update, text: "Cached body")
    var delta = response.batch.entities
    var post = PostPatch(id: PostIdentity(postID: "fixture-post"))
    post.counts[.likes] = .value(4)
    delta.posts = [post]
    try await store.commit(
      NormalizedBatch(entities: delta, patch: response.batch.patch, issues: []), ticket: update,
      lease: response.lease)
    let after = try await projector.project(store.snapshot(page))
    #expect(after.count == before.count && after.first?.id == before.first?.id)
    guard case .post(let counted) = after.first?.children.first?.content else {
      Issue.record("Missing updated row")
      return
    }
    #expect(counted.id == first.id && counted.counts[.likes] == 4)
    #expect(counted.revision > first.revision && after != before)

    // A translation belongs to the text it translated, not to the post's identity.
    let translated = PostTranslationState.translated(
      Translation(sourceRevision: "rev-1", text: "Translated", detectedSource: nil, provider: "x"))
    #expect(translated.visibleTranslation(for: "rev-1")?.text == "Translated")
    #expect(translated.isShowing(for: "rev-1"))
    #expect(translated.visibleTranslation(for: "rev-2") == nil)
    #expect(!translated.isShowing(for: "rev-2"))
    #expect(translated.visibleTranslation(for: nil) == nil)
    #expect(!PostTranslationState.idle.isShowing(for: "rev-1"))
    #expect(PostTranslationState.translating.isShowing(for: "rev-2"))
    #expect(PostTranslationState.failed.isShowing(for: nil))
  }

  @Test func projectorKeepsUnavailableReferencesHiddenAndUpdatesIndependentUserFields() async throws
  {
    let store = TimelineStore()
    let projector = TimelineProjector()
    let page = try await seed(store)
    let before = try await projector.project(store.snapshot(page))
    guard case .post(let post) = before.first?.children.first?.content else {
      Issue.record("Missing row")
      return
    }
    #expect(String(post.text?.characters ?? AttributedString().characters) == "Cached body")
    #expect(post.quote?.available == false)
    #expect(before.first?.occurrences.count == 1)
    let update = try await store.begin(.prepend, binding: page)
    var response = delivery(update, text: "Cached body")
    var delta = EntityDelta()
    var user = UserPatch(id: UserIdentity(userID: "fixture-user"), fetchedAt: Date())
    user.name = .value("Renamed author")
    delta.users = [user]
    response = TimelineReadDelivery(
      batch: NormalizedBatch(
        entities: delta, patch: TimelinePatch(query: query, direction: .prepend, instructions: []),
        issues: []), lease: response.lease, receivedAt: Date())
    try await store.commit(response.batch, ticket: update, lease: response.lease)
    let changed = try await projector.project(store.snapshot(page))
    #expect(changed != before)
    let hidden = try await seed(store, hidden: true)
    let rows = try await projector.project(store.snapshot(hidden))
    guard case .post(let restricted) = rows.first?.children.first?.content else {
      Issue.record("Missing restricted row")
      return
    }
    #expect(restricted.text == nil)
    #expect(restricted.media.isEmpty)
    #expect(rows.first?.occurrences.isEmpty == true)
  }

  @Test(
    .timeLimit(.minutes(1)),
    arguments: [("recent", false), ("likes", false), ("recent", true), ("likes", true)]
  ) @MainActor
  func entityOnlyReplyCacheStillLoadsItsFirstPageWhenAutomaticRefreshIsOff(
    sort: String, savedFocal: Bool
  )
    async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root)
    let writer = TimelineStore()
    try await write(writer, binding: try await seed(writer), cache: cache)
    let source = ControlledTimelineSource()
    var iterator = await source.started().makeAsyncIterator()
    let reader = TimelineReader(store: TimelineStore(), cache: cache, source: source)
    let detail = QueryIdentity(
      account: account.id, timeline: .post, owner: "fixture-post", sort: sort)
    if savedFocal {
      let focal = try await writer.bind(slotID: UUID(), query: detail, account: account)
      #expect(try await writer.seedEntityPage(focal))
      try await write(writer, binding: focal, cache: cache)
    }
    let model = TimelinePageModel()
    model.start(query: detail, account: account, reader: reader, automaticRefresh: false)
    let first = try #require(await iterator.next())
    #expect(first.binding.query == detail && first.direction == .refresh && first.cursor == nil)
    try await waitFor(model) { !model.rows.isEmpty }
    #expect(model.cacheState == .entityOnly)
    #expect(model.rows.first?.id.entryID == "local-detail")
    let rendering = model.renderingID
    let initialRow = try #require(model.rows.first)
    let focalIdentity = initialRow.renderingIdentity
    #expect(model.renderingIdentity(for: initialRow.id) == focalIdentity)
    #expect(model.entryIdentity(for: focalIdentity) == initialRow.id)
    model.visibleEntries([initialRow.id], renderingID: rendering)
    model.recordContentPosition(initialRow.id, y: 20, renderingID: rendering)
    model.recordScrollOffset(56, renderingID: rendering, normalizedOffset: 56)
    model.automaticRefresh(false, renderingID: model.renderingID)
    #expect(model.loadingDirections == [.refresh])
    await source.complete(first, text: "First actual reply page", entryID: "reply-first")
    try await waitFor(model) {
      model.cacheState == .fresh && model.rows.first?.id.entryID == "reply-first"
    }
    let committedRow = try #require(model.rows.first)
    #expect(model.renderingID == rendering)
    #expect(committedRow.renderingIdentity == focalIdentity)
    #expect(committedRow.renderingChildren[0].id == initialRow.renderingChildren[0].id)
    #expect(model.renderingIdentity(for: committedRow.id) == focalIdentity)
    #expect(model.entryIdentity(for: focalIdentity) == committedRow.id)
    #expect(model.isVisible(committedRow.id.entryID) && !model.isVisible(initialRow.id.entryID))
    #expect(model.visibleContentPosition(committedRow.id.entryID) == 20)
    #expect(model.currentViewport == ViewportAnchor(entryID: committedRow.id.entryID, offset: 36))
    let nextSession = AccountRef(id: account.id, sessionGeneration: account.sessionGeneration + 1)
    #expect(model.entryIdentity(for: .focal(detail, nextSession)) == nil)
    #expect(model.entryIdentity(for: .entry(committedRow.id)) == committedRow.id)
    model.stop()
    #expect(model.entryIdentity(for: focalIdentity) == nil)
    let reopened = TimelinePageModel()
    reopened.start(query: detail, account: account, reader: reader, automaticRefresh: false)
    try await waitFor(reopened) { reopened.phase == .ready && !reopened.rows.isEmpty }
    #expect(reopened.cacheState == .fresh && reopened.loadingDirections.isEmpty)
    #expect(reopened.rows.first?.id.entryID == "reply-first")
    reopened.stop()
  }

  @Test(.timeLimit(.minutes(1))) @MainActor
  func replySortSwitchRejectsOldResultsAndReadsOnlyTheNewModesBottom() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let source = ControlledTimelineSource()
    let starts = await source.started()
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root), source: source)
    let model = TimelinePageModel()
    let recent = QueryIdentity(
      account: account.id, timeline: .post, owner: "SYNTHETIC", sort: "recent")
    let likes = QueryIdentity(
      account: account.id, timeline: .post, owner: "SYNTHETIC", sort: "likes")
    model.start(query: recent, account: account, reader: reader)
    var iterator = starts.makeAsyncIterator()
    let old = try #require(await iterator.next())
    model.start(query: likes, account: account, reader: reader)
    let current = try #require(await iterator.next())
    #expect(current.binding.query == likes && old.binding.query == recent)
    await source.complete(current, text: "Likes current", entryID: "likes-first")
    try await waitFor(
      model,
      predicate: {
        model.state?.fetchedAt != nil && !model.rows.isEmpty && model.loadingDirections.isEmpty
      })
    await source.complete(old, text: "Recent stale", entryID: "recent-stale")
    await Task.yield()
    #expect(model.rows.map(\.id.entryID) == ["likes-first"])
    model.load(.append)
    let append = try #require(await iterator.next())
    #expect(append.binding.query == likes && append.cursor?.token == "older")
    await source.complete(append, text: "Likes next", entryID: "likes-next")
    try await waitFor(model, predicate: { model.rows.count == 2 })
    #expect(model.rows.map(\.id.entryID) == ["likes-first", "likes-next"])
    model.stop()
  }

  @Test(.timeLimit(.minutes(1))) @MainActor
  func reopeningSameQueryDoesNotReuseOldBindingOrAcceptItsLateResponse() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let source = ControlledTimelineSource()
    let starts = await source.started()
    let store = TimelineStore()
    let reader = TimelineReader(
      store: store, cache: try TimelineFileCache(root: root), source: source)
    let model = TimelinePageModel()
    model.start(query: query, account: account, reader: reader)
    var iterator = starts.makeAsyncIterator()
    let old = try #require(await iterator.next())
    let oldSnapshots = try await store.snapshots(old.binding)
    model.stop()
    model.start(query: query, account: account, reader: reader)
    let current = try #require(await iterator.next())
    #expect(old.binding.identity != current.binding.identity)
    for await _ in oldSnapshots {}
    await source.complete(current, text: "Current body")
    try await waitFor(model, predicate: { model.state?.fetchedAt != nil && !model.rows.isEmpty })
    await source.complete(old, text: "Stale body")
    await Task.yield()
    guard case .post(let post) = model.rows.first?.children.first?.content else {
      Issue.record("Missing current row")
      return
    }
    #expect(String(post.text?.characters ?? AttributedString().characters) == "Current body")
    #expect(model.owns(query: query, account: account))
    model.stop()
    #expect(model.rows.isEmpty)
  }
  @Test(.timeLimit(.minutes(1))) @MainActor
  func newPostJumpClearsTheWholeNoticeAndIgnoresStalePages() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let source = ControlledTimelineSource()
    var reads = await source.started().makeAsyncIterator()
    let model = TimelinePageModel()
    model.start(
      query: query, account: account,
      reader: TimelineReader(
        store: TimelineStore(), cache: try TimelineFileCache(root: root), source: source))
    defer { model.stop() }
    await source.complete(try #require(await reads.next()), text: "Initial")
    try await waitFor(model) { !model.rows.isEmpty }
    let original = try #require(model.rows.first?.id)
    model.visibleEntries([original], renderingID: model.renderingID)
    for number in 1...3 {
      model.reload()
      await source.complete(
        try #require(await reads.next()), text: "New \(number)", entryID: "new-\(number)")
      try await waitFor(model) { model.rows.first?.id.entryID == "new-\(number)" }
    }
    let before = model.rows
    #expect(model.newPostCount == 3)
    #expect(!model.consumeNewPosts(renderingID: UUID()))
    #expect(model.newPostCount == 3)
    #expect(model.consumeNewPosts(renderingID: model.renderingID))
    #expect(model.newPostCount == 0 && !model.hasNewPosts)
    #expect(model.rows == before)
    model.visibleEntries([original], renderingID: model.renderingID)
    #expect(!model.hasNewPosts)
    #expect(!model.consumeNewPosts(renderingID: model.renderingID))
  }

  @Test(.timeLimit(.minutes(1))) @MainActor
  func newPostCountTracksAppearancesAndNeverRecountsReadRows() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let source = ControlledTimelineSource()
    var reads = await source.started().makeAsyncIterator()
    let model = TimelinePageModel()
    model.start(
      query: query, account: account,
      reader: TimelineReader(
        store: TimelineStore(), cache: try TimelineFileCache(root: root), source: source))
    await source.complete(try #require(await reads.next()), text: "Initial")
    try await waitFor(model) { !model.rows.isEmpty }
    let original = try #require(model.rows.first?.id)
    model.visibleEntries([original], renderingID: model.renderingID)
    for number in 1...3 {
      model.reload()
      await source.complete(
        try #require(await reads.next()), text: "New \(number)", entryID: "new-\(number)")
      try await waitFor(model) { model.rows.first?.id.entryID == "new-\(number)" }
      #expect(model.newPostCount == number)
    }
    let ids = Dictionary(uniqueKeysWithValues: model.rows.map { ($0.id.entryID, $0.id) })
    let oldest = try #require(ids["new-1"])
    model.visibleEntries([oldest], renderingID: UUID())
    #expect(model.newPostCount == 3)
    model.visibleEntries([oldest, original], renderingID: model.renderingID)
    #expect(model.newPostCount == 2)
    model.visibleEntries([try #require(ids["new-2"]), oldest], renderingID: model.renderingID)
    #expect(model.newPostCount == 1)
    model.visibleEntries([original], renderingID: model.renderingID)
    #expect(model.newPostCount == 1)
    model.visibleEntries([try #require(ids["new-3"])], renderingID: model.renderingID)
    #expect(model.newPostCount == 0 && !model.hasNewPosts)
    model.visibleEntries([original], renderingID: model.renderingID)
    #expect(!model.hasNewPosts)
    model.stop()
    #expect(model.newPostCount == 0)
  }

  @Test(.timeLimit(.minutes(1))) @MainActor
  func readingANewPostWhilePresentationIsSuspendedCannotRestoreItsCount() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let source = ControlledTimelineSource()
    var reads = await source.started().makeAsyncIterator()
    let gate = ControlledTimelinePresentation()
    var results = await gate.started().makeAsyncIterator()
    let model = TimelinePageModel(
      projector: TimelineProjector(), prepare: { input in try await gate.prepare(input) })
    model.start(
      query: query, account: account,
      reader: TimelineReader(
        store: TimelineStore(), cache: try TimelineFileCache(root: root), source: source))
    await source.complete(try #require(await reads.next()), text: "Initial")
    try await waitFor(model) { !model.rows.isEmpty }
    model.reload()
    await source.complete(try #require(await reads.next()), text: "New", entryID: "new")
    try await waitFor(model) { model.hasNewPosts }
    await gate.pause()
    let pending = try #require(model.applyReadingProjection(.init(hideRecommendedFollows: false)))
    let prepared = try #require(await results.next())
    model.visibleEntries([try #require(model.rows.first?.id)], renderingID: model.renderingID)
    #expect(model.newPostCount == 0)
    await gate.pass()
    await gate.resume(prepared.id)
    await pending.value
    #expect(model.newPostCount == 0 && !model.hasNewPosts)
    model.stop()
  }

  @Test(.timeLimit(.minutes(1))) @MainActor
  func newPostsNoticeOnlyTracksNewVisibleAppearancesAfterARefreshAndClearsWithThePage() async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let source = ControlledTimelineSource()
    var iterator = await source.started().makeAsyncIterator()
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root), source: source)
    let model = TimelinePageModel()
    model.start(query: query, account: account, reader: reader)
    await source.complete(try #require(await iterator.next()), text: "Initial")
    try await waitFor(model) { !model.rows.isEmpty }
    #expect(!model.hasNewPosts)
    model.reload()
    await source.complete(
      try #require(await iterator.next()), text: "New appearance", entryID: "new-entry")
    try await waitFor(model) { model.hasNewPosts }
    #expect(model.rows.contains { $0.id.entryID == "fixture-entry" })
    model.clearNewPostNotice()
    #expect(!model.hasNewPosts)
    model.stop()
    #expect(!model.hasNewPosts)
  }

  @Test(.timeLimit(.minutes(1)), arguments: [TimelineKind.post, .user]) @MainActor
  func placeholderReplacementNeverReportsANewPrefix(_ timeline: TimelineKind) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let source = ControlledTimelineSource()
    var iterator = await source.started().makeAsyncIterator()
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root), source: source)
    let model = TimelinePageModel()
    model.start(
      query: QueryIdentity(account: account.id, timeline: timeline, owner: "fixture-post"),
      account: account, reader: reader)
    await source.complete(try #require(await iterator.next()), text: "Initial")
    try await waitFor(model) { !model.rows.isEmpty }
    #expect(!model.hasNewPosts)
    model.reload()
    await source.complete(
      try #require(await iterator.next()), text: "New appearance", entryID: "new-entry",
      replacing: true)
    try await waitFor(model) { model.rows.contains { $0.id.entryID == "new-entry" } }
    #expect(!model.hasNewPosts)
    #expect(!model.rows.contains { $0.id.entryID == "fixture-entry" })
    model.clearNewPostNotice()
    #expect(!model.hasNewPosts)
    model.stop()
    #expect(!model.hasNewPosts)
  }

  @Test(.timeLimit(.minutes(1))) @MainActor
  func localSearchRangeDoesNotStartAnInitialOrAutomaticReadButAllowsExplicitReading() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let source = ControlledTimelineSource()
    var events = await source.started().makeAsyncIterator()
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root), source: source)
    let model = TimelinePageModel()
    model.start(query: query, account: account, reader: reader)
    model.useLoadedContentOnly(true)
    try await waitFor(model) { model.phase == .ready }
    model.sceneActivity(false, renderingID: model.renderingID)
    model.sceneActivity(true, renderingID: model.renderingID)
    model.load(.refresh, reason: .automatic)
    #expect(model.loadingDirections.isEmpty)
    #expect(await source.requestCount() == 0)
    model.load(.refresh)
    await source.complete(try #require(await events.next()), text: "Explicit local-range refresh")
    try await waitFor(model) { model.state?.loads[.refresh] == .idle }
    #expect(await source.requestCount() == 1)
    model.useLoadedContentOnly(false)
    #expect(await source.requestCount() == 1)
    model.stop()
  }

  /// A transient transport failure does not stop the page: its next automatic chance (the
  /// page becoming active again) reads once more.
  @Test(.timeLimit(.minutes(1))) @MainActor
  func transportFailureReadsAgainOnTheNextAutomaticChance() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let source = ControlledTimelineSource()
    var events = await source.started().makeAsyncIterator()
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root), source: source)
    let model = TimelinePageModel()
    model.start(query: query, account: account, reader: reader)
    await source.fail(try #require(await events.next()), URLError(.secureConnectionFailed))
    try await waitFor(model) { model.state?.loads[.refresh] == .failed(.transport) }
    while !model.loadingDirections.isEmpty { await Task.yield() }
    model.sceneActivity(false, renderingID: model.renderingID)
    model.sceneActivity(true, renderingID: model.renderingID)
    if model.loadingDirections.isEmpty { model.load(.refresh, reason: .automatic) }
    #expect(model.loadingDirections == [.refresh])
    await source.complete(try #require(await events.next()), text: "Automatic read recovered")
    try await waitFor(model) { model.state?.loads[.refresh] == .idle }
    #expect(await source.requestCount() == 2)
    model.stop()
  }

  /// A refresh that stops the page's automatic reads does not stop scrolling for older posts.
  @Test(.timeLimit(.minutes(1))) @MainActor
  func aStoppedRefreshStillLetsScrollingLoadOlderPosts() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let source = ControlledTimelineSource()
    var events = await source.started().makeAsyncIterator()
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root), source: source)
    let model = TimelinePageModel()
    model.start(query: query, account: account, reader: reader)
    defer { model.stop() }
    await source.complete(try #require(await events.next()), text: "Initial")
    try await waitFor(model) { model.state?.loads[.refresh] == .idle && !model.rows.isEmpty }
    while !model.loadingDirections.isEmpty { await Task.yield() }
    model.load(.refresh)
    await source.fail(try #require(await events.next()), RequestFailure.unavailable)
    try await waitFor(model) { model.state?.loads[.refresh] == .failed(.unavailable) }
    while !model.loadingDirections.isEmpty { await Task.yield() }
    model.load(.refresh, reason: .automatic)
    #expect(model.loadingDirections.isEmpty)
    #expect(model.loadOlderIfAvailable())
    let older = try #require(await events.next())
    #expect(older.direction == .append)
    await source.complete(older, text: "Older", entryID: "older-entry")
    try await waitFor(model) { model.state?.loads[.append] != .loading(older.requestID) }
    #expect(await source.requestCount() == 3)
  }

  @Test(.timeLimit(.minutes(1))) @MainActor
  func localThrottleHasItsOwnFailureAndStopsRepeatedAndAutomaticReads() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let source = ControlledTimelineSource()
    var events = await source.started().makeAsyncIterator()
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root), source: source)
    let model = TimelinePageModel()
    model.start(query: query, account: account, reader: reader)
    let first = try #require(await events.next())
    await source.fail(first, RequestFailure.scheduling(.localThrottle(retryAfter: .seconds(30))))
    try await waitFor(model) {
      model.state?.loads[.refresh] == .failed(.localThrottle) && model.cooldown.waiting
    }
    while !model.loadingDirections.isEmpty {
      try Task.checkCancellation()
      await Task.yield()
    }
    model.load(.refresh)
    model.sceneActivity(false, renderingID: model.renderingID)
    model.sceneActivity(true, renderingID: model.renderingID)
    #expect(await source.requestCount() == 1)
    #expect(model.loadingDirections.isEmpty)
    model.cooldown.reset()
    model.load(.refresh)
    let retry = try #require(await events.next())
    await source.complete(retry, text: "Explicit retry after the local wait")
    try await waitFor(model) { model.state?.loads[.refresh] == .idle }
    #expect(await source.requestCount() == 2)
    model.stop()
  }

  @Test(.timeLimit(.minutes(1))) @MainActor
  func confirmationEntriesShareOneFreshReadButANewerWriteStartsAnother() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let source = ControlledTimelineSource()
    var events = await source.started().makeAsyncIterator()
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root), source: source)
    let model = TimelinePageModel()
    model.start(query: query, account: account, reader: reader, refresh: false)
    try await waitFor(model) { model.phase == .ready }
    let barrier = ContinuousClock.now
    model.reload(notBefore: barrier)
    let first = try #require(await events.next())
    #expect(first.readNotBefore == barrier)
    model.reload(notBefore: barrier)
    await source.complete(first, text: "One shared fresh read")
    try await waitFor(model) { !model.rows.isEmpty && model.state?.loads[.refresh] == .idle }
    while !model.loadingDirections.isEmpty {
      try Task.checkCancellation()
      await Task.yield()
    }
    model.reload(notBefore: barrier)
    #expect(model.loadingDirections.isEmpty)
    #expect(await source.requestCount() == 1)
    let afterWrite = ContinuousClock.now
    model.reload(notBefore: afterWrite)
    let second = try #require(await events.next())
    #expect(second.readNotBefore == afterWrite && second.requestID != first.requestID)
    await source.complete(second, text: "After a later write")
    try await waitFor(model) { model.state?.loads[.refresh] == .idle }
    #expect(await source.requestCount() == 2)
    model.stop()
  }

  /// A reload starts a new refresh while one is under way; the earlier answer, which may
  /// predate a change, never reaches the page.
  @Test(.timeLimit(.minutes(1))) @MainActor
  func reloadReplacesARefreshUnderWay() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let source = ControlledTimelineSource()
    var iterator = await source.started().makeAsyncIterator()
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root), source: source)
    let model = TimelinePageModel()
    model.start(query: query, account: account, reader: reader)
    let early = try #require(await iterator.next())
    model.load(.refresh)
    model.reload()
    let late = try #require(await iterator.next())
    #expect(late.direction == .refresh && late.requestID != early.requestID)
    #expect(late.readNotBefore != nil && early.readNotBefore == nil)
    await source.complete(early, text: "Before the change")
    await source.complete(late, text: "After the change")
    try await waitFor(model) { model.state?.loads[.refresh] == .idle && !model.rows.isEmpty }
    guard case .post(let post) = model.rows.first?.children.first?.content else {
      Issue.record("Missing row")
      return
    }
    #expect(String(post.text?.characters ?? AttributedString().characters) == "After the change")
    model.stop()
  }

  /// Covering a page retains its return source and reading state, while relationship rereads
  /// wait for that page to become active again.
  @Test(.timeLimit(.minutes(1))) @MainActor
  func coveredPageKeepsRowsAndDefersReloadUntilReturn() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let source = ControlledTimelineSource()
    var iterator = await source.started().makeAsyncIterator()
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root), source: source)
    let model = TimelinePageModel()
    model.start(query: query, account: account, reader: reader)
    let initial = try #require(await iterator.next())
    await source.complete(initial, text: "Return source")
    try await waitFor(model) { !model.rows.isEmpty && model.state?.loads[.refresh] == .idle }
    // jobs is ObservationIgnored: its completion follows the observable idle snapshot and
    // cannot wake waitFor. Wait cooperatively for that finite job under the test time limit.
    while !model.loadingDirections.isEmpty {
      try Task.checkCancellation()
      await Task.yield()
    }
    let rendering = model.renderingID
    let rows = model.rows.map(\.id)
    model.sceneActivity(false, renderingID: rendering)
    model.exposureActive(false, renderingID: rendering)
    model.reload()
    model.reload()
    model.loadOlderIfAvailable()
    #expect(model.loadingDirections.isEmpty)
    #expect(model.rows.map(\.id) == rows && model.renderingID == rendering)
    model.sceneActivity(true, renderingID: rendering)
    let resumed = try #require(await iterator.next())
    #expect(resumed.direction == .refresh)
    await source.complete(resumed, text: "Updated on return")
    try await waitFor(model) { model.state?.loads[.refresh] == .idle }
    while !model.loadingDirections.isEmpty {
      try Task.checkCancellation()
      await Task.yield()
    }
    #expect(model.renderingID == rendering)
    model.stop()
  }

  /// Visibility can arrive after start replaced the rendering ID and before cache restoration.
  /// Resuming the current rendering starts the initial read without requiring another task.
  @Test(.timeLimit(.minutes(1))) @MainActor
  func currentRenderingResumesInitialReadDuringOpening() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let source = ControlledTimelineSource()
    var iterator = await source.started().makeAsyncIterator()
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root), source: source)
    let model = TimelinePageModel()
    let beforeStart = model.renderingID
    model.start(query: query, account: account, reader: reader, sceneActive: false)
    #expect(model.renderingID != beforeStart && model.phase == .opening)
    model.sceneActivity(true, renderingID: beforeStart)
    #expect(model.loadingDirections.isEmpty)
    model.sceneActivity(true, renderingID: model.renderingID)
    let initial = try #require(await iterator.next())
    #expect(initial.direction == .refresh)
    await source.complete(initial, text: "Visible after starting")
    try await waitFor(model) { !model.rows.isEmpty && model.state?.loads[.refresh] == .idle }
    while !model.loadingDirections.isEmpty {
      try Task.checkCancellation()
      await Task.yield()
    }
    model.stop()
  }

  /// Reload while opening is still required for a fresh cache, but covering the page before
  /// restoration defers the request until the page returns.
  @Test(.timeLimit(.minutes(1))) @MainActor
  func coveredOpeningDefersRequestedFreshReloadUntilReturn() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root)
    let writer = TimelineStore()
    try await write(writer, binding: try await seed(writer), cache: cache)
    let source = ControlledTimelineSource()
    var iterator = await source.started().makeAsyncIterator()
    let reader = TimelineReader(store: TimelineStore(), cache: cache, source: source)
    let model = TimelinePageModel()
    model.start(query: query, account: account, reader: reader)
    let rendering = model.renderingID
    #expect(model.phase == .opening)
    model.reload()
    model.sceneActivity(false, renderingID: rendering)
    try await waitFor(model) { model.phase == .ready && !model.rows.isEmpty }
    #expect(model.cacheState == .fresh && model.loadingDirections.isEmpty)
    model.sceneActivity(true, renderingID: rendering)
    let deferred = try #require(await iterator.next())
    #expect(deferred.direction == .refresh)
    await source.complete(deferred, text: "Required fresh reload on return")
    try await waitFor(model) { model.state?.loads[.refresh] == .idle }
    while !model.loadingDirections.isEmpty {
      try Task.checkCancellation()
      await Task.yield()
    }
    guard case .post(let post) = model.rows.first?.children.first?.content else {
      Issue.record("Missing reloaded row")
      return
    }
    #expect(
      String(post.text?.characters ?? AttributedString().characters)
        == "Required fresh reload on return")
    #expect(model.renderingID == rendering)
    model.stop()
  }

  /// A hidden reload followed by an early return precedes the async fresh-cache restore.
  /// Restoration must consume that pending request, rather than letting the fresh gate skip it.
  @Test(.timeLimit(.minutes(1))) @MainActor
  func returnBeforeFreshRestoreConsumesHiddenReloadExactlyOnce() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root)
    let writer = TimelineStore()
    try await write(writer, binding: try await seed(writer), cache: cache)
    let source = ControlledTimelineSource()
    var iterator = await source.started().makeAsyncIterator()
    let reader = TimelineReader(store: TimelineStore(), cache: cache, source: source)
    let model = TimelinePageModel()
    model.start(query: query, account: account, reader: reader, sceneActive: false)
    let rendering = model.renderingID
    model.reload()
    model.sceneActivity(true, renderingID: rendering)
    #expect(model.phase == .opening)
    let requested = try #require(await iterator.next())
    #expect(model.cacheState == .fresh && requested.direction == .refresh)
    await source.complete(requested, text: "Pending reload completed after early return")
    try await waitFor(model) { model.state?.loads[.refresh] == .idle && !model.rows.isEmpty }
    while !model.loadingDirections.isEmpty {
      try Task.checkCancellation()
      await Task.yield()
    }
    // Consuming the pending intent avoids another request on a later ordinary return.
    model.sceneActivity(false, renderingID: rendering)
    model.sceneActivity(true, renderingID: rendering)
    #expect(model.loadingDirections.isEmpty)
    guard case .post(let post) = model.rows.first?.children.first?.content else {
      Issue.record("Missing requested row")
      return
    }
    #expect(
      String(post.text?.characters ?? AttributedString().characters)
        == "Pending reload completed after early return")
    model.stop()
  }

  /// Old rows remain visible while filters project, but cannot be a keyboard write target.
  /// Results from superseded rule revisions are rejected both before and after the new result.
  @Test(.timeLimit(.minutes(1))) @MainActor
  func keyboardWritesWaitForCurrentFiltersAndRejectSupersededProjections() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root)
    let writer = TimelineStore()
    try await write(writer, binding: try await seed(writer), cache: cache)
    let projector = ControlledTimelineProjector()
    var starts = await projector.started().makeAsyncIterator()
    let reader = TimelineReader(
      store: TimelineStore(), cache: cache, source: UnconfiguredTimelineDataSource())
    let model = TimelinePageModel(projector: projector)
    model.start(query: query, account: account, reader: reader)
    try await waitFor(model) { model.acceptedFilterRevision == 0 && !model.rows.isEmpty }
    model.moveFocus(by: 1)
    #expect(model.focusedPost(matchingFilterRevision: 0)?.id != nil)
    let hidden = try FilterRuleSet.compile([
      FilterRule(
        id: "cached", order: 0, expression: FilterExpression(kind: .keyword, source: "Cached body"))
    ]).get()
    func revision(_ number: UInt64, rules: FilterRuleSet) -> TimelineFilters {
      TimelineFilters(account: account.id, revision: number, rules: rules, settled: true)
    }
    await projector.pause()
    let old = try #require(model.reproject(revision(1, rules: .empty)))
    let oldID = try #require(await starts.next())
    let current = try #require(model.reproject(revision(2, rules: hidden)))
    let currentID = try #require(await starts.next())
    #expect(model.focusedPost != nil && model.focusedPost(matchingFilterRevision: 2) == nil)
    await projector.resume(oldID)
    await old.value
    #expect(model.acceptedFilterRevision == 0 && model.focusedPost != nil)
    #expect(model.focusedPost(matchingFilterRevision: 2) == nil)
    await projector.resume(currentID)
    await current.value
    #expect(model.acceptedFilterRevision == 2 && model.rows.isEmpty && model.focusedPost == nil)

    let late = try #require(model.reproject(revision(3, rules: hidden)))
    let lateID = try #require(await starts.next())
    let latest = try #require(model.reproject(revision(4, rules: .empty)))
    let latestID = try #require(await starts.next())
    await projector.resume(latestID)
    await latest.value
    model.moveFocus(by: 1)
    #expect(model.focusedPost(matchingFilterRevision: 4)?.id != nil)
    await projector.resume(lateID)
    await late.value
    #expect(model.acceptedFilterRevision == 4 && !model.rows.isEmpty)
    #expect(model.focusedPost(matchingFilterRevision: 4)?.id != nil)
    model.stop()
    #expect(model.acceptedFilterRevision == nil && model.focusedPost == nil)
  }

  /// A reload asked for while the page opens runs once its snapshot is restored, even a fresh
  /// snapshot that would otherwise stay on screen without a read.
  @Test(.timeLimit(.minutes(1))) @MainActor
  func reloadDuringOpeningRefreshesAFreshSnapshot() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root)
    let writer = TimelineStore()
    try await write(writer, binding: try await seed(writer), cache: cache)
    let source = ControlledTimelineSource()
    var iterator = await source.started().makeAsyncIterator()
    let reader = TimelineReader(store: TimelineStore(), cache: cache, source: source)
    let model = TimelinePageModel()
    model.start(query: query, account: account, reader: reader)
    #expect(model.phase == .opening)
    model.reload()
    let ticket = try #require(await iterator.next())
    #expect(ticket.direction == .refresh)
    #expect(model.cacheState == .fresh)
    await source.complete(ticket, text: "Read again")
    try await waitFor(model) { model.state?.loads[.refresh] == .idle }
    model.stop()
  }

  @Test(.timeLimit(.minutes(1))) @MainActor
  func disablingAutomaticRefreshKeepsExplicitAndConfirmationReasonsAcrossOfflineRecovery()
    async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root)
    let writer = TimelineStore()
    try await write(
      writer, binding: try await seed(writer, fetchedAt: Date().addingTimeInterval(-600)),
      cache: cache)
    let source = ControlledTimelineSource()
    var iterator = await source.started().makeAsyncIterator()
    let model = TimelinePageModel()
    model.start(
      query: query, account: account,
      reader: TimelineReader(store: TimelineStore(), cache: cache, source: source),
      path: NetworkPathState(generation: 1, isSatisfied: false), automaticRefresh: false)
    try await waitFor(model) { model.phase == .ready && !model.rows.isEmpty }
    #expect(model.loadingDirections.isEmpty && model.cacheState == .stale)
    model.sceneActivity(false, renderingID: model.renderingID)
    model.sceneActivity(true, renderingID: model.renderingID)
    #expect(model.loadingDirections.isEmpty)
    model.load(.refresh, reason: .automatic)
    #expect(model.loadingDirections.isEmpty)
    model.load(.refresh)
    let explicit = try #require(await iterator.next())
    await source.fail(explicit, URLError(.notConnectedToInternet))
    while model.awaitingPathDirections != [.refresh] { await Task.yield() }
    model.networkPath(
      NetworkPathState(generation: 2, isSatisfied: true), renderingID: model.renderingID)
    let retry = try #require(await iterator.next())
    await source.complete(retry, text: "Explicit recovery")
    try await waitFor(model) { model.state?.loads[.refresh] == .idle }
    while !model.loadingDirections.isEmpty { await Task.yield() }
    model.sceneActivity(false, renderingID: model.renderingID)
    model.reload()
    model.sceneActivity(true, renderingID: model.renderingID)
    let confirmation = try #require(await iterator.next())
    await source.complete(confirmation, text: "Necessary confirmation")
    try await waitFor(model) { model.state?.loads[.refresh] == .idle }
    model.stop()
  }

  @Test(.timeLimit(.minutes(1))) @MainActor
  func automaticOfflineIntentDoesNotBecomeAnExplicitRetryWhenTheSettingChanges() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root)
    let writer = TimelineStore()
    try await write(
      writer, binding: try await seed(writer, fetchedAt: Date().addingTimeInterval(-600)),
      cache: cache)
    let source = ControlledTimelineSource()
    var iterator = await source.started().makeAsyncIterator()
    let model = TimelinePageModel()
    model.start(
      query: query, account: account,
      reader: TimelineReader(store: TimelineStore(), cache: cache, source: source),
      path: NetworkPathState(generation: 1, isSatisfied: false))
    let automatic = try #require(await iterator.next())
    await source.fail(automatic, URLError(.notConnectedToInternet))
    while model.awaitingPathDirections != [.refresh] { await Task.yield() }
    model.automaticRefresh(false, renderingID: model.renderingID)
    model.networkPath(
      NetworkPathState(generation: 2, isSatisfied: true), renderingID: model.renderingID)
    model.sceneActivity(false, renderingID: model.renderingID)
    model.sceneActivity(true, renderingID: model.renderingID)
    #expect(model.loadingDirections.isEmpty && model.awaitingPathDirections == [.refresh])
    model.stop()
  }

  @Test(.timeLimit(.minutes(1))) @MainActor
  func test_PLATFORM_07_freshPagesReopenOfflineWhileStalePagesRefresh() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root)
    let source = ControlledTimelineSource()
    var iterator = await source.started().makeAsyncIterator()
    let writer = TimelineStore()
    try await write(writer, binding: try await seed(writer), cache: cache)
    let reader = TimelineReader(store: TimelineStore(), cache: cache, source: source)
    // Switching back to a tab reopens the page; a fresh snapshot stays on screen offline.
    let fresh = TimelinePageModel()
    fresh.start(query: query, account: account, reader: reader)
    try await waitFor(fresh) { fresh.phase == .ready && !fresh.rows.isEmpty }
    #expect(fresh.cacheState == .fresh)
    #expect(fresh.loadingDirections.isEmpty)
    fresh.stop()

    let staleQuery = QueryIdentity(account: account.id, timeline: .home, sort: "ranked")
    let old = try await seed(
      writer, query: staleQuery, fetchedAt: Date().addingTimeInterval(-301))
    try await write(writer, binding: old, cache: cache)
    let stale = TimelinePageModel()
    stale.start(query: staleQuery, account: account, reader: reader)
    let ticket = try #require(await iterator.next())
    #expect(ticket.binding.query == staleQuery && ticket.direction == .refresh)
    #expect(stale.cacheState == .stale)
    // A refresh clears the old exhausted marker before its response arrives. Geometry
    // changes and manual paging must not consume that stale bottom cursor meanwhile.
    stale.loadOlderIfAvailable()
    stale.load(.append)
    #expect(stale.loadingDirections == [.refresh])
    await source.complete(ticket, text: "Refreshed")
    try await waitFor(stale) { stale.state?.loads[.refresh] == .idle }
    // A committed refresh replaces the saved page, so it is no longer labelled as saved content.
    try await waitFor(stale) { stale.cacheState == .fresh }
    stale.stop()
  }

  @Test(.timeLimit(.minutes(1))) @MainActor
  func test_SESSION_07_readsWithoutAPathRetryOnceUnderANewerUsablePath() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let source = ControlledTimelineSource()
    var iterator = await source.started().makeAsyncIterator()
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root), source: source)
    let model = TimelinePageModel()
    model.start(
      query: query, account: account, reader: reader,
      path: NetworkPathState(generation: 1, isSatisfied: false))
    let rendering = model.renderingID
    let first = try #require(await iterator.next())
    await source.fail(first, URLError(.notConnectedToInternet))
    try await waitFor(model) { model.state?.loads[.refresh] == .failed(.offline) }
    while model.awaitingPathDirections != [.refresh] { await Task.yield() }
    #expect(model.loadingDirections.isEmpty)
    // Neither a path that is still unusable nor the same report again starts anything.
    model.networkPath(NetworkPathState(generation: 2, isSatisfied: false), renderingID: rendering)
    model.networkPath(NetworkPathState(generation: 2, isSatisfied: false), renderingID: rendering)
    #expect(model.loadingDirections.isEmpty)
    // A report meant for an earlier rendering of the page is ignored.
    model.networkPath(NetworkPathState(generation: 3, isSatisfied: true), renderingID: UUID())
    #expect(model.loadingDirections.isEmpty)
    model.networkPath(NetworkPathState(generation: 3, isSatisfied: true), renderingID: rendering)
    #expect(model.loadingDirections == [.refresh] && model.awaitingPathDirections.isEmpty)
    let second = try #require(await iterator.next())
    #expect(second.direction == .refresh)
    // Failing again under the path it started with waits for yet another path.
    await source.fail(second, URLError(.cannotFindHost))
    while model.awaitingPathDirections != [.refresh] { await Task.yield() }
    #expect(model.loadingDirections.isEmpty)

    // In the background a new path waits; the retry runs once the scene is active again.
    model.sceneActivity(false, renderingID: rendering)
    model.networkPath(NetworkPathState(generation: 4, isSatisfied: true), renderingID: rendering)
    #expect(model.loadingDirections.isEmpty)
    model.sceneActivity(true, renderingID: rendering)
    #expect(model.loadingDirections == [.refresh])
    let third = try #require(await iterator.next())
    await source.complete(third, text: "Back online")
    try await waitFor(model) { model.state?.loads[.refresh] == .idle && !model.rows.isEmpty }
    // The refresh job ends after its snapshot is saved, a little after the rows appear.
    while !model.loadingDirections.isEmpty {
      try Task.checkCancellation()
      await Task.yield()
    }
    #expect(model.awaitingPathDirections.isEmpty)

    // Older posts that failed without a path retry alone, and only once, while the refreshed
    // page stays. A path that changed during the read retries at once.
    model.load(.append)
    let older = try #require(await iterator.next())
    #expect(older.direction == .append)
    model.networkPath(NetworkPathState(generation: 5, isSatisfied: true), renderingID: rendering)
    await source.fail(older, URLError(.networkConnectionLost))
    let retried = try #require(await iterator.next())
    #expect(retried.direction == .append && model.loadingDirections == [.append])
    #expect(!model.rows.isEmpty)
    // Any other failure waits for the person, whatever the path does.
    await source.fail(retried, URLError(.badServerResponse))
    try await waitFor(model) { model.state?.loads[.append] == .failed(.transport) }
    while !model.loadingDirections.isEmpty {
      try Task.checkCancellation()
      await Task.yield()
    }
    model.networkPath(NetworkPathState(generation: 6, isSatisfied: true), renderingID: rendering)
    #expect(model.loadingDirections.isEmpty && model.awaitingPathDirections.isEmpty)

    // Returning to a page whose data is still fresh retries only what waited for a path.
    model.load(.append)
    let manual = try #require(await iterator.next())
    await source.fail(manual, URLError(.dnsLookupFailed))
    while model.awaitingPathDirections != [.append] { await Task.yield() }
    model.sceneActivity(false, renderingID: rendering)
    model.networkPath(NetworkPathState(generation: 7, isSatisfied: true), renderingID: rendering)
    #expect(model.loadingDirections.isEmpty)
    model.sceneActivity(true, renderingID: rendering)
    #expect(model.loadingDirections == [.append])
    let resumed = try #require(await iterator.next())
    #expect(resumed.direction == .append)
    await source.complete(resumed, text: "Older")
    while !model.loadingDirections.isEmpty {
      try Task.checkCancellation()
      await Task.yield()
    }
    #expect(model.awaitingPathDirections.isEmpty)
    model.stop()
    #expect(model.awaitingPathDirections.isEmpty)
  }

  @Test(.timeLimit(.minutes(1))) @MainActor
  func test_PLATFORM_07_foregroundReturnRefreshesOnlyPastTheThreshold() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root)
    let source = ControlledTimelineSource()
    var iterator = await source.started().makeAsyncIterator()
    let writer = TimelineStore()
    try await write(writer, binding: try await seed(writer), cache: cache)
    let reader = TimelineReader(store: TimelineStore(), cache: cache, source: source)
    var now = Date()
    let model = TimelinePageModel(now: { now })
    model.start(query: query, account: account, reader: reader)
    try await waitFor(model) { model.phase == .ready && model.state?.fetchedAt != nil }
    let rendering = model.renderingID
    model.sceneActivity(false, renderingID: rendering)
    now += 60
    model.sceneActivity(true, renderingID: rendering)
    #expect(model.loadingDirections.isEmpty)
    model.sceneActivity(false, renderingID: rendering)
    now += 600
    // Time passing in the background is not a reason to send anything.
    #expect(model.loadingDirections.isEmpty)
    model.sceneActivity(true, renderingID: rendering)
    #expect(model.loadingDirections == [.refresh])
    let ticket = try #require(await iterator.next())
    await source.complete(ticket, text: "Foreground")
    try await waitFor(model) { model.state?.loads[.refresh] == .idle }
    model.stop()

    // A page opened while the scene is inactive waits for activation, even without a snapshot.
    let waiting = TimelinePageModel(now: { now })
    let other = QueryIdentity(account: account.id, timeline: .bookmarks)
    waiting.start(query: other, account: account, reader: reader, sceneActive: false)
    try await waitFor(waiting) { waiting.phase == .ready }
    #expect(waiting.cacheState == .missing && waiting.loadingDirections.isEmpty)
    waiting.sceneActivity(true, renderingID: waiting.renderingID)
    let pending = try #require(await iterator.next())
    #expect(pending.binding.query == other)
    await source.complete(pending, text: "Pending")
    try await waitFor(waiting) { waiting.state?.loads[.refresh] == .idle }
    waiting.stop()
    #expect(!TimelineRefreshGate().isStale(fetchedAt: now, now: now.addingTimeInterval(299)))
    #expect(TimelineRefreshGate().isStale(fetchedAt: now, now: now.addingTimeInterval(-1)))
  }

  /// A model that never refreshes by itself (the Me tab's profile) reads again only when asked
  /// while its scene is active and its data is older than the gate the caller names.
  @Test(.timeLimit(.minutes(1))) @MainActor
  func askedRefreshesOnlyPastTheNamedGateWhileActive() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root)
    let source = ControlledTimelineSource()
    var iterator = await source.started().makeAsyncIterator()
    let writer = TimelineStore()
    try await write(writer, binding: try await seed(writer), cache: cache)
    let reader = TimelineReader(store: TimelineStore(), cache: cache, source: source)
    var now = Date()
    let model = TimelinePageModel(
      refreshGate: TimelineRefreshGate(minimumAge: .greatestFiniteMagnitude), now: { now })
    // Asked before the page has opened: nothing to compare yet.
    model.refreshIfOlder(than: TimelineRefreshGate())
    #expect(model.loadingDirections.isEmpty)
    model.start(query: query, account: account, reader: reader, refresh: false)
    try await waitFor(model) { model.phase == .ready && model.state?.fetchedAt != nil }
    let rendering = model.renderingID
    now += 60
    model.refreshIfOlder(than: TimelineRefreshGate())
    #expect(model.loadingDirections.isEmpty)
    now += 600
    model.sceneActivity(false, renderingID: rendering)
    model.refreshIfOlder(than: TimelineRefreshGate())
    #expect(model.loadingDirections.isEmpty)
    // Its own gate keeps the return to the foreground quiet.
    model.sceneActivity(true, renderingID: rendering)
    #expect(model.loadingDirections.isEmpty)
    model.refreshIfOlder(than: TimelineRefreshGate())
    #expect(model.loadingDirections == [.refresh])
    model.refreshIfOlder(than: TimelineRefreshGate())
    let ticket = try #require(await iterator.next())
    #expect(ticket.direction == .refresh)
    await source.complete(ticket, text: "Read while shown")
    try await waitFor(model) { model.state?.loads[.refresh] == .idle }
    while !model.loadingDirections.isEmpty {
      try Task.checkCancellation()
      await Task.yield()
    }
    // Just read: shown again soon after, it stays as it is.
    now = Date()
    model.refreshIfOlder(than: TimelineRefreshGate())
    #expect(model.loadingDirections.isEmpty)
    model.stop()
  }

  @Test func profileRowsCarryOnlyStatedCountsAndHideThemWhenUnavailable() async throws {
    let store = TimelineStore()
    let profileQuery = QueryIdentity(account: account.id, timeline: .user, owner: "fixture-user")
    let binding = try await store.bind(slotID: UUID(), query: profileQuery, account: account)
    let ticket = try await store.begin(.refresh, binding: binding)
    var user = UserPatch(id: UserIdentity(userID: "fixture-user"), fetchedAt: Date())
    user.name = .value("Fixture author")
    user.followers = .value(1200)
    user.posts = .value(48)
    var entities = EntityDelta()
    entities.users = [user]
    let entry = TimelineEntry(
      id: EntryIdentity(query: profileQuery, entryID: "profile"), sortIndex: "1",
      content: .item(.user(UserIdentity(userID: "fixture-user"))))
    try await store.commit(
      NormalizedBatch(
        entities: entities,
        patch: TimelinePatch(
          query: profileQuery, direction: .refresh, instructions: [.add([entry])]), issues: []),
      ticket: ticket,
      lease: RequestLease(
        credential: CredentialRef(account: account, audience: .xWeb, mode: .cookie, revision: 1),
        queryGeneration: ticket.generation))
    let rows = try await TimelineProjector().project(store.snapshot(binding))
    guard case .user(let row) = rows.first?.children.first?.content else {
      Issue.record("Missing profile row")
      return
    }
    #expect(row.followers == 1200 && row.following == nil && row.name == "Fixture author")
    #expect(row.posts == 48)
  }

  @Test(.timeLimit(.minutes(1))) @MainActor
  func keyboardFocusFollowsLoadedRowsAndResetsWhenThePageCloses() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root)
    let writer = TimelineStore()
    try await write(writer, binding: try await seed(writer), cache: cache)
    let reader = TimelineReader(
      store: TimelineStore(), cache: cache, source: UnconfiguredTimelineDataSource())
    let model = TimelinePageModel()
    #expect(model.moveFocus(by: 1) == nil)
    model.start(query: query, account: account, reader: reader)
    try await waitFor(model) { !model.rows.isEmpty }
    #expect(model.moveFocus(by: 1)?.entryID == "fixture-entry")
    #expect(model.focusedRoute == .post(PostIdentity(postID: "fixture-post")))
    model.stop()
    #expect(model.focus.entry == nil && model.focusedRoute == nil)
  }

  @Test @MainActor func retainedSectionsReturnOnlyWhenExplicitlySelectedAndRejectStaleClaims()
    async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root),
      source: UnconfiguredTimelineDataSource())
    let other = QueryIdentity(
      account: account.id, timeline: .user, owner: "subject", child: "replies")
    let first = TimelinePageModel()
    let second = TimelinePageModel()
    first.start(query: query, account: account, reader: reader, refresh: false)
    second.start(query: other, account: account, reader: reader, refresh: false)
    defer {
      first.stop()
      second.stop()
    }
    let firstScope = ReadingZoomScope(owner: account)
    let secondScope = ReadingZoomScope(owner: account)
    let selection = ReadingKeyboardSelection()
    let hub = ReadingKeyboardCoordinator(owner: account)
    func claim(_ model: TimelinePageModel, _ scope: ReadingZoomScope, _ query: QueryIdentity)
      -> ReadingKeyboardClaim
    {
      ReadingKeyboardClaim(
        page: scope.id, owner: account, query: query, tab: .lists, depth: 1, enabled: true,
        filterRevision: 0, revealed: [], selectionID: selection.id, selection: selection,
        model: model, scope: scope)
    }
    selection.select(query, owner: account)
    hub.update(claim(first, firstScope, query))
    #expect(hub.current(owner: account, tab: .lists, depth: 1)?.page == firstScope.id)
    selection.select(other, owner: account)
    // The new section arrives before the old section's disappear/disable callback.
    hub.update(claim(second, secondScope, other))
    hub.update(claim(first, firstScope, query))
    #expect(hub.current(owner: account, tab: .lists, depth: 1)?.page == secondScope.id)
    selection.select(query, owner: account)
    hub.update(claim(first, firstScope, query))
    hub.update(claim(second, secondScope, other))
    #expect(hub.current(owner: account, tab: .lists, depth: 1)?.page == firstScope.id)
    let staleOwner = AccountRef(id: account.id, sessionGeneration: account.sessionGeneration + 1)
    selection.select(query, owner: staleOwner)
    #expect(hub.current(owner: account, tab: .lists, depth: 1) == nil)
  }

  @Test @MainActor func keyboardClaimsSelectCurrentDepthAndRetireOnlyTheirOwnPage() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root)
    let writer = TimelineStore()
    try await write(writer, binding: try await seed(writer), cache: cache)
    let reader = TimelineReader(
      store: TimelineStore(), cache: cache, source: UnconfiguredTimelineDataSource())
    let model = TimelinePageModel()
    model.start(query: query, account: account, reader: reader)
    defer { model.stop() }
    try await waitFor(model) { !model.rows.isEmpty }
    let hub = ReadingKeyboardCoordinator(owner: account)
    let shallow = ReadingZoomScope(owner: account)
    let deep = ReadingZoomScope(owner: account)
    func claim(
      _ scope: ReadingZoomScope, depth: Int, enabled: Bool = true,
      revision: UInt64 = 0
    ) -> ReadingKeyboardClaim {
      ReadingKeyboardClaim(
        page: scope.id, owner: account, query: query, tab: .home, depth: depth,
        enabled: enabled, filterRevision: revision, revealed: [], model: model, scope: scope)
    }
    hub.update(claim(shallow, depth: 0))
    hub.update(claim(deep, depth: 1))
    #expect(hub.current(owner: account, tab: .home, depth: 1)?.page == deep.id)
    // The shell's popped path selects the surviving shallow target before disappear callbacks.
    #expect(hub.current(owner: account, tab: .home, depth: 0)?.page == shallow.id)
    #expect(hub.current(owner: account, tab: .search, depth: 0) == nil)
    #expect(hub.current(owner: account, tab: .home, depth: 2) == nil)
    let otherOwner = AccountRef(id: account.id, sessionGeneration: 2)
    #expect(hub.current(owner: otherOwner, tab: .home, depth: 0) == nil)
    #expect(model.focus.entry == nil)
    _ = hub.current(owner: account, tab: .home, depth: 0)?.model?.moveFocus(by: 1)
    #expect(model.focus.entry?.entryID == "fixture-entry")
    #expect(hub.current(owner: account, tab: .home, depth: 0)?.likePost != nil)
    hub.update(claim(shallow, depth: 0, revision: 99))
    #expect(hub.current(owner: account, tab: .home, depth: 0)?.likePost == nil)
    hub.update(claim(shallow, depth: 0, enabled: false))
    #expect(hub.current(owner: account, tab: .home, depth: 0) == nil)
    var replacement: ReadingZoomScope? = ReadingZoomScope(owner: account)
    let replacementID = try #require(replacement).id
    hub.update(claim(try #require(replacement), depth: 1))
    // A late callback from the still-alive old page cannot reclaim this path position.
    hub.update(claim(deep, depth: 1))
    #expect(hub.current(owner: account, tab: .home, depth: 1)?.page == replacementID)
    hub.retire(deep.id)
    hub.update(claim(deep, depth: 1))
    #expect(hub.current(owner: account, tab: .home, depth: 1)?.page == replacementID)
    replacement = nil
    hub.update(claim(deep, depth: 1))
    #expect(hub.current(owner: account, tab: .home, depth: 1) == nil)
    hub.update(claim(shallow, depth: 0))
    shallow.invalidate()
    #expect(hub.current(owner: account, tab: .home, depth: 0) == nil)
    let resumed = ReadingZoomScope(owner: account)
    hub.update(claim(resumed, depth: 1))
    #expect(hub.current(owner: account, tab: .home, depth: 1)?.page == resumed.id)
    model.stop()
    #expect(hub.current(owner: account, tab: .home, depth: 1) == nil)
    let otherHub = ReadingKeyboardCoordinator(owner: otherOwner)
    otherHub.update(claim(deep, depth: 1))
    #expect(otherHub.activeOwner == otherOwner)
    #expect(otherHub.current(owner: account, tab: .home, depth: 1) == nil)
    hub.clear()
    #expect(hub.current(owner: account, tab: .home, depth: 0) == nil)
  }

  @Test @MainActor func postRowRenderingPreservesTextAndSupportsPlatformSizing() async throws {
    let store = TimelineStore()
    let binding = try await seed(
      store,
      text:
        "Reading a saved post. 这是一段用于验证换行、链接和动态字体的合成文字。 Visit https://example.invalid/guide for more context. 🐦"
    )
    let rows = try await TimelineProjector().project(store.snapshot(binding))
    guard case .post(let post) = rows.first?.children.first?.content else {
      Issue.record("Missing post")
      return
    }
    let sizes: [(String, DynamicTypeSize)] = [
      ("regular", .large), ("accessibility", .accessibility2),
    ]
    var baselineHeight = 0
    for (name, size) in sizes {
      let content = TimelinePostView(
        post: post, images: PreviewImages(),
        environment: MediaEnvironment(isExpensive: false, isConstrained: false, isLowPower: false),
        openMedia: { _, _ in }
      )
      .padding(16).frame(width: 375).background(.white)
      .environment(\.colorScheme, .light).environment(\.dynamicTypeSize, size)
      let renderer = ImageRenderer(content: content)
      renderer.scale = 2
      let image = try #require(renderer.cgImage)
      #expect(image.width == 750)
      #expect(image.height > 200)
      if name == "regular" { baselineHeight = image.height }
      #if os(iOS)
        if name == "accessibility" { #expect(image.height > baselineHeight) }
      #else
        #expect(baselineHeight > 0)
      #endif
      if let directory = ProcessInfo.processInfo.environment["ROOST_UI_SNAPSHOT_DIR"] {
        let url = URL(fileURLWithPath: directory).appendingPathComponent("post-" + name + ".png")
        try FileManager.default.createDirectory(
          at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let destination = try #require(
          CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
      }
    }
  }

}
