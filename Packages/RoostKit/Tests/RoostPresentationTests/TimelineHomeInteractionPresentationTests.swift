import Foundation
import Observation
import RoostApplication
import RoostIdentity
import RoostPersistence
import RoostTestSupport
import RoostText
import Synchronization
import Testing

@testable import RoostDomain
@testable import RoostUI

private actor ForwardingProjector: TimelineProjecting {
  private let inner = TimelineProjector()
  func project(_ snapshot: TimelineSnapshot, filters: FilterRuleSet) async throws
    -> [TimelineEntryRow]
  {
    try await inner.project(snapshot, filters: filters)
  }
}

private actor GatedPreparation {
  private var calls = 0
  private var suspended = false
  private var gate: TestSuspension?
  nonisolated let entered = TestEvents<Void>()

  func count() -> Int { calls }

  func pause() {
    suspended = true
    gate = TestSuspension()
  }

  func release() {
    suspended = false
    gate?.release()
    gate = nil
  }

  func prepare(_ input: TimelinePresentationInput) async throws -> TimelinePresentation {
    calls += 1
    let presentation = try await TimelinePresentation.prepare(input)
    if suspended, let gate {
      entered.send(())
      try await gate.wait()
    }
    return presentation
  }
}

@Suite(.timeLimit(.minutes(1))) @MainActor struct TimelineHomeInteractionPresentationTests {
  private let owner = AccountRef(id: AccountID(userID: "home-reader"), sessionGeneration: 1)

  private func homeQuery(sort: String = "ranked") -> QueryIdentity {
    QueryIdentity(account: owner.id, timeline: .home, sort: sort)
  }

  private func textDocument(_ value: String) -> TextDocument {
    TextDocument(rawText: value, textRevision: value, indexUnit: .unicodeScalar)
  }

  private func feedbackTree(_ id: String) -> TimelineFeedback {
    TimelineFeedback(
      roots: [id],
      actions: [
        id: .init(
          id: id, type: "SeeFewer", prompt: id, confirmation: id, childKeys: [], hasUndo: true,
          encodedFeedbackRequest: nil, percentEncodedQuery: "")
      ])
  }

  private func seedBatch(for query: QueryIdentity) -> NormalizedBatch {
    let normalAuthor = UserIdentity(userID: "author-normal")
    let listedAuthor = UserIdentity(userID: "author-listed")
    let p1 = PostIdentity(postID: "p1")
    let p2 = PostIdentity(postID: "p2")
    let p3 = PostIdentity(postID: "p3")
    let p4 = PostIdentity(postID: "p4")
    let pHiddenChild = PostIdentity(postID: "p-hidden-child")
    let pSibling = PostIdentity(postID: "p-sibling")
    let repostOuter = PostIdentity(postID: "p1-repost-outer")

    var post1 = PostPatch(id: p1)
    post1.author = .value(normalAuthor)
    post1.content = .value(.plain(textDocument("Primary ranked post")))
    post1.counts[.likes] = .value(10)
    post1.counts[.bookmarks] = .value(2)

    var post2 = PostPatch(id: p2)
    post2.author = .value(normalAuthor)
    post2.content = .value(.plain(textDocument("Quoting the primary post")))
    post2.quote = .value(.present(p1))
    post2.counts[.likes] = .value(3)

    var post3 = PostPatch(id: p3)
    post3.author = .value(normalAuthor)
    post3.content = .value(.plain(textDocument("Unchanged neighbor post")))
    post3.counts[.likes] = .value(7)

    var post4 = PostPatch(id: p4)
    post4.author = .value(normalAuthor)
    post4.content = .value(.plain(textDocument("Hidden mute-me post")))
    post4.counts[.likes] = .value(1)

    var hiddenChild = PostPatch(id: pHiddenChild)
    hiddenChild.author = .value(normalAuthor)
    hiddenChild.content = .value(.plain(textDocument("Module mute-me child")))

    var sibling = PostPatch(id: pSibling)
    sibling.author = .value(normalAuthor)
    sibling.content = .value(.plain(textDocument("Module visible sibling")))

    var outer = PostPatch(id: repostOuter)
    outer.author = .value(listedAuthor)
    outer.repost = .value(.present(p1))

    var normalUser = UserPatch(id: normalAuthor, fetchedAt: Date())
    normalUser.name = .value("Normal Author")
    normalUser.username = .value("normal_author")

    var listedUser = UserPatch(id: listedAuthor, fetchedAt: Date())
    listedUser.name = .value("Listed Bot")
    listedUser.username = .value("listed_bot")

    var entities = EntityDelta()
    entities.posts = [post1, post2, post3, post4, hiddenChild, sibling, outer]
    entities.postViewers = [
      PostViewerPatch(
        account: owner.id, post: p1,
        fields: [.liked: .value(false), .bookmarked: .value(false)],
        visibility: .value(.visible)),
      PostViewerPatch(
        account: owner.id, post: p4,
        fields: [.liked: .value(false)],
        visibility: .value(.visible)),
    ]
    entities.users = [normalUser, listedUser]

    let entries: [TimelineEntry] = [
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "entry-direct"), sortIndex: "60",
        content: .item(.post(.present(p1), repost: nil)),
        feedback: feedbackTree("fb-direct")),
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "entry-duplicate"), sortIndex: "50",
        content: .item(.post(.present(p1), repost: nil))),
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "entry-quote"), sortIndex: "40",
        content: .item(.post(.present(p2), repost: nil))),
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "entry-repost-module"), sortIndex: "30",
        content: .module([
          TimelineModuleItem(
            id: "child-hidden", content: .post(.present(pHiddenChild), repost: nil)),
          TimelineModuleItem(
            id: "child-repost",
            content: .post(
              .present(repostOuter),
              repost: RepostContext(
                outerPost: repostOuter, actor: listedAuthor, original: .present(p1)))),
          TimelineModuleItem(
            id: "child-sibling", content: .post(.present(pSibling), repost: nil)),
        ])),
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "entry-unchanged"), sortIndex: "20",
        content: .item(.post(.present(p3), repost: nil))),
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "entry-hidden"), sortIndex: "10",
        content: .item(.post(.present(p4), repost: nil))),
    ]

    return NormalizedBatch(
      entities: entities,
      patch: TimelinePatch(
        query: query, direction: .refresh, instructions: [.add(entries)], cursors: [:]),
      issues: [])
  }

  private func commit(_ batch: NormalizedBatch, into store: TimelineStore, binding: TimelineBinding)
    async throws
  {
    let ticket = try await store.begin(.refresh, binding: binding)
    let lease = RequestLease(
      credential: CredentialRef(account: owner, audience: .xWeb, mode: .cookie, revision: 1),
      queryGeneration: ticket.generation)
    try await store.commit(batch, ticket: ticket, lease: lease)
  }

  private func post(in model: TimelinePageModel, entryID: String, childIndex: Int = 0)
    -> PostRowModel?
  {
    guard let row = model.rows.first(where: { $0.id.entryID == entryID }),
      row.children.indices.contains(childIndex),
      case .post(let post) = row.children[childIndex].content
    else { return nil }
    return post
  }

  @Test func homeInteractionMatchesFullPrepareAndPreservesUnchangedVersionsAndNotifications()
    async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = TimelineStore()
    let reader = TimelineReader(
      store: store, cache: try TimelineFileCache(root: root),
      source: UnconfiguredTimelineDataSource())
    let query = homeQuery()
    let filters = TimelineFilters(
      account: owner.id, revision: 1, rules: .empty, settled: true,
      feedKeywords: try KeywordFilterList(text: "mute-me").makeMatcher(),
      hardLabor: HardLaborHandleMatcher(handles: ["listed_bot"]))
    let options = ReadingProjectionOptions(
      hideRecommendedFollows: true, deduplicate: true, hiddenPostTypes: [])

    let fastPrepares = Mutex(0)
    let fullPrepares = Mutex(0)
    let fastModel = TimelinePageModel(
      projector: TimelineProjector(),
      prepare: { input in
        fastPrepares.withLock { $0 += 1 }
        return try await TimelinePresentation.prepare(input)
      })
    let fullModel = TimelinePageModel(
      projector: ForwardingProjector(),
      prepare: { input in
        fullPrepares.withLock { $0 += 1 }
        return try await TimelinePresentation.prepare(input)
      })
    defer {
      fastModel.stop()
      fullModel.stop()
    }

    fastModel.start(
      query: query, account: owner, reader: reader, refresh: false, filters: filters,
      projection: options)
    fullModel.start(
      query: query, account: owner, reader: reader, refresh: false, filters: filters,
      projection: options)
    try await waitForObservation {
      fastModel.phase == .ready && fastModel.binding != nil
        && fullModel.phase == .ready && fullModel.binding != nil
    }
    let fastBinding = try #require(fastModel.binding)
    let fullBinding = try #require(fullModel.binding)
    let batch = seedBatch(for: query)
    try await commit(batch, into: store, binding: fastBinding)
    try await commit(batch, into: store, binding: fullBinding)
    try await waitForObservation { fastModel.rows.count == 4 && fullModel.rows.count == 4 }

    fastModel.moveFocus(by: 1)
    fullModel.moveFocus(by: 1)
    #expect(fastModel.focusedPost?.id == PostIdentity(postID: "p1"))
    #expect(fastModel.anchorAliases == ["entry-duplicate": "entry-direct"])
    #expect(fastModel.rows == fullModel.rows)

    let baselineFastPrepares = fastPrepares.withLock { $0 }
    let baselineFullPrepares = fullPrepares.withLock { $0 }
    let initialVersions = fastModel.rowVersions
    let directID = EntryIdentity(query: query, entryID: "entry-direct")
    let quoteID = EntryIdentity(query: query, entryID: "entry-quote")
    let moduleID = EntryIdentity(query: query, entryID: "entry-repost-module")
    let unchangedID = EntryIdentity(query: query, entryID: "entry-unchanged")

    let stateNotifications = Mutex(0)
    let feedbackNotifications = Mutex(0)
    withObservationTracking {
      _ = fastModel.state
    } onChange: {
      stateNotifications.withLock { $0 += 1 }
    }
    withObservationTracking {
      _ = fastModel.feedbackIndex
    } onChange: {
      feedbackNotifications.withLock { $0 += 1 }
    }

    _ = try await store.confirmPostInteraction(
      .like, value: true, outcome: .applied, post: PostIdentity(postID: "p1"), account: owner)
    try await waitForObservation {
      self.post(in: fastModel, entryID: "entry-direct")?.viewer[.liked] == true
        && self.post(in: fullModel, entryID: "entry-direct")?.viewer[.liked] == true
    }

    _ = try await store.confirmPostInteraction(
      .bookmark, value: true, outcome: .applied, post: PostIdentity(postID: "p1"), account: owner)
    try await waitForObservation {
      self.post(in: fastModel, entryID: "entry-direct")?.viewer[.bookmarked] == true
        && self.post(in: fullModel, entryID: "entry-direct")?.viewer[.bookmarked] == true
    }

    #expect(fastPrepares.withLock { $0 } == baselineFastPrepares)
    #expect(fullPrepares.withLock { $0 } == baselineFullPrepares + 2)
    #expect(stateNotifications.withLock { $0 } == 0)
    #expect(feedbackNotifications.withLock { $0 } == 0)

    #expect(fastModel.rows == fullModel.rows)
    #expect(fastModel.rowIndices == fullModel.rowIndices)
    #expect(fastModel.rowIDs == fullModel.rowIDs)
    #expect(fastModel.orderedRowIDs == fullModel.orderedRowIDs)
    #expect(fastModel.anchorAliases == fullModel.anchorAliases)
    #expect(fastModel.keyboardTargets == fullModel.keyboardTargets)
    #expect(fastModel.keyboardTargets.modules == [2: .init(postIndex: 0, routeIndex: 0)])
    for row in fastModel.rows {
      #expect(fastModel.keyboardPost(for: row.id) == fullModel.keyboardPost(for: row.id))
      #expect(fastModel.keyboardRoute(for: row.id) == fullModel.keyboardRoute(for: row.id))
    }
    #expect(fastModel.focusedPost == fullModel.focusedPost)
    #expect(fastModel.focusedRoute == fullModel.focusedRoute)
    #expect(fastModel.focusedPost?.counts[.likes] == 11)
    #expect(fastModel.focusedPost?.counts[.bookmarks] == 3)
    let moduleKeyboardPost = try #require(fastModel.keyboardPost(for: moduleID))
    #expect(moduleKeyboardPost.viewer[.liked] == true)
    #expect(moduleKeyboardPost.filtered?.source == HardLaborFilterList.sourceID)
    #expect(
      TimelineKeyboardLike.target(moduleKeyboardPost, owner: owner, enabled: true, revealed: [])
        == nil)
    #expect(fastModel.matchingLocalPostCount == fullModel.matchingLocalPostCount)
    #expect(fastModel.containsPost == fullModel.containsPost)
    #expect(fastModel.storedFeedbackIndex == fullModel.storedFeedbackIndex)

    let repostPost = try #require(post(in: fastModel, entryID: "entry-repost-module"))
    #expect(repostPost.viewer[.liked] == true && repostPost.viewer[.bookmarked] == true)
    #expect(repostPost.filtered?.source == HardLaborFilterList.sourceID)

    #expect(fastModel.rowVersions[directID] != initialVersions[directID])
    #expect(fastModel.rowVersions[quoteID] != initialVersions[quoteID])
    #expect(fastModel.rowVersions[moduleID] != initialVersions[moduleID])
    #expect(fastModel.rowVersions[unchangedID] == initialVersions[unchangedID])

    // Confirming a like on a keyword-hidden post must not trigger row notifications.
    // Following it with a store begin(.refresh) lets us observe completion via `state` without
    // polling @ObservationIgnored storage.
    let versionsBeforeHiddenLike = fastModel.rowVersions
    let revisionBeforeHiddenLike = fastModel.rowsRevision
    let rowNotifications = Mutex(0)
    withObservationTracking {
      _ = fastModel.rows
    } onChange: {
      rowNotifications.withLock { $0 += 1 }
    }
    _ = try await store.confirmPostInteraction(
      .like, value: true, outcome: .applied, post: PostIdentity(postID: "p4"), account: owner)
    let expectedRevision = try await store.snapshot(fastBinding).contentRevision
    let hiddenDrainTicket = try await store.begin(.refresh, binding: fastBinding)
    try await waitForObservation {
      fastModel.state?.loads[.refresh] == .loading(hiddenDrainTicket.requestID)
    }
    #expect(fastModel.projectedSnapshot?.contentRevision == expectedRevision)
    #expect(fastPrepares.withLock { $0 } == baselineFastPrepares)
    #expect(rowNotifications.withLock { $0 } == 0)
    #expect(fastModel.rowsRevision == revisionBeforeHiddenLike)
    #expect(fastModel.rowVersions == versionsBeforeHiddenLike)
  }

  @Test func adjacentViewportBeginAndFailStateChangesPublishWithoutFullPrepare() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = TimelineStore()
    let reader = TimelineReader(
      store: store, cache: try TimelineFileCache(root: root),
      source: UnconfiguredTimelineDataSource())
    let query = homeQuery()
    let prepares = Mutex(0)
    let model = TimelinePageModel(
      projector: TimelineProjector(),
      prepare: { input in
        prepares.withLock { $0 += 1 }
        return try await TimelinePresentation.prepare(input)
      })
    defer { model.stop() }

    model.start(query: query, account: owner, reader: reader, refresh: false)
    try await waitForObservation { model.phase == .ready && model.binding != nil }
    let binding = try #require(model.binding)
    try await commit(seedBatch(for: query), into: store, binding: binding)
    try await waitForObservation { model.rows.count == 6 }
    let baselinePrepares = prepares.withLock { $0 }

    // Viewport update followed by a like carries the new viewport in the same delta snapshot.
    let anchor = ViewportAnchor(entryID: "entry-quote", offset: 42)
    try await store.setViewport(anchor, binding: binding, observation: 1)
    let stateChanges = Mutex(0)
    withObservationTracking {
      _ = model.state
    } onChange: {
      stateChanges.withLock { $0 += 1 }
    }
    _ = try await store.confirmPostInteraction(
      .like, value: true, outcome: .applied, post: PostIdentity(postID: "p1"), account: owner)
    try await waitForObservation {
      self.post(in: model, entryID: "entry-direct")?.viewer[.liked] == true
        && model.state?.viewport == anchor
    }
    #expect(prepares.withLock { $0 } == baselinePrepares)
    #expect(stateChanges.withLock { $0 } == 1)

    // Detach the live stream so we can deterministically feed snapshots combining a post
    // interaction delta with begin(.refresh) and then with fail(.offline) in one step each.
    model.observation?.cancel()
    model.observation = nil
    let beforeBegin = try #require(model.projectedSnapshot)
    let projector = try #require(model.projector as? TimelineProjector)
    _ = try await store.confirmPostInteraction(
      .bookmark, value: true, outcome: .applied, post: PostIdentity(postID: "p1"), account: owner)
    let refreshTicket = try await store.begin(.refresh, binding: binding)
    let loadingWithDelta = try await store.snapshot(binding)
    #expect(
      loadingWithDelta.postInteractionDelta?.previousContentRevision == beforeBegin.contentRevision)
    let loadingRaw = try await projector.project(loadingWithDelta, filters: .empty)
    let loadingSequence = model.acceptedSequence + 10
    try await model.prepareAndAccept(
      loadingWithDelta, rows: loadingRaw, token: model.renderingID, sequence: loadingSequence,
      filterRevision: model.filterRevision)
    #expect(prepares.withLock { $0 } == baselinePrepares)
    #expect(post(in: model, entryID: "entry-direct")?.viewer[.bookmarked] == true)
    #expect(model.state?.loads[.refresh] == .loading(refreshTicket.requestID))
    #expect(model.storedFeedbackIndex.generation == loadingWithDelta.state.generation)

    let beforeFail = try #require(model.projectedSnapshot)
    _ = try await store.confirmPostInteraction(
      .like, value: false, outcome: .applied, post: PostIdentity(postID: "p1"), account: owner)
    await store.fail(refreshTicket, reason: .offline)
    let failedWithDelta = try await store.snapshot(binding)
    #expect(
      failedWithDelta.postInteractionDelta?.previousContentRevision == beforeFail.contentRevision)
    let failedRaw = try await projector.project(failedWithDelta, filters: .empty)
    try await model.prepareAndAccept(
      failedWithDelta, rows: failedRaw, token: model.renderingID, sequence: loadingSequence + 1,
      filterRevision: model.filterRevision)
    #expect(prepares.withLock { $0 } == baselinePrepares)
    #expect(post(in: model, entryID: "entry-direct")?.viewer[.liked] == false)
    #expect(model.state?.loads[.refresh] == .failed(.offline))
  }

  @Test func nonHomeTimelinesAndCustomProjectorsAlwaysRunFullPrepare() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = TimelineStore()
    let reader = TimelineReader(
      store: store, cache: try TimelineFileCache(root: root),
      source: UnconfiguredTimelineDataSource())

    let bookmarksPrepares = Mutex(0)
    let bookmarksModel = TimelinePageModel(
      projector: TimelineProjector(),
      prepare: { input in
        bookmarksPrepares.withLock { $0 += 1 }
        return try await TimelinePresentation.prepare(input)
      })
    let customPrepares = Mutex(0)
    let customProjectorModel = TimelinePageModel(
      projector: ForwardingProjector(),
      prepare: { input in
        customPrepares.withLock { $0 += 1 }
        return try await TimelinePresentation.prepare(input)
      })
    defer {
      bookmarksModel.stop()
      customProjectorModel.stop()
    }

    let bookmarksQuery = QueryIdentity(account: owner.id, timeline: .bookmarks)
    let home = homeQuery()
    bookmarksModel.start(query: bookmarksQuery, account: owner, reader: reader, refresh: false)
    customProjectorModel.start(query: home, account: owner, reader: reader, refresh: false)
    try await waitForObservation {
      bookmarksModel.phase == .ready && bookmarksModel.binding != nil
        && customProjectorModel.phase == .ready && customProjectorModel.binding != nil
    }
    try await commit(
      seedBatch(for: bookmarksQuery), into: store, binding: try #require(bookmarksModel.binding))
    try await commit(
      seedBatch(for: home), into: store, binding: try #require(customProjectorModel.binding))
    try await waitForObservation {
      bookmarksModel.rows.count == 6 && customProjectorModel.rows.count == 6
    }

    let baselineBookmarks = bookmarksPrepares.withLock { $0 }
    let baselineCustom = customPrepares.withLock { $0 }
    _ = try await store.confirmPostInteraction(
      .like, value: true, outcome: .applied, post: PostIdentity(postID: "p1"), account: owner)
    try await waitForObservation {
      self.post(in: bookmarksModel, entryID: "entry-direct")?.viewer[.liked] == true
        && self.post(in: customProjectorModel, entryID: "entry-direct")?.viewer[.liked] == true
    }
    #expect(bookmarksPrepares.withLock { $0 } == baselineBookmarks + 1)
    #expect(customPrepares.withLock { $0 } == baselineCustom + 1)
  }

  @Test func interleavedOptionsRebaseSkippedRevisionAndStopFallBackSafely() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = TimelineStore()
    let reader = TimelineReader(
      store: store, cache: try TimelineFileCache(root: root),
      source: UnconfiguredTimelineDataSource())
    let query = homeQuery()
    let gate = GatedPreparation()
    let model = TimelinePageModel(
      projector: TimelineProjector(),
      prepare: { input in try await gate.prepare(input) })
    defer { model.stop() }

    model.start(query: query, account: owner, reader: reader, refresh: false)
    try await waitForObservation { model.phase == .ready && model.binding != nil }
    let binding = try #require(model.binding)
    try await commit(seedBatch(for: query), into: store, binding: binding)
    try await waitForObservation { model.rows.count == 6 }
    let baselineCalls = await gate.count()

    // 1. Interleaved local options change pauses prepare: incoming post interaction must not
    //    take the fast path with stale options, and final rows must reflect both changes.
    var entered = gate.entered.stream.makeAsyncIterator()
    await gate.pause()
    let optionsTask = try #require(
      model.applyReadingProjection(
        ReadingProjectionOptions(hideRecommendedFollows: true, deduplicate: true)))
    _ = await entered.next()
    _ = try await store.confirmPostInteraction(
      .like, value: true, outcome: .applied, post: PostIdentity(postID: "p1"), account: owner)
    // Wait until the post interaction also enters full prepare before releasing the gate.
    _ = await entered.next()
    await gate.release()
    await optionsTask.value
    try await waitForObservation {
      model.rows.count == 5 && self.post(in: model, entryID: "entry-direct")?.viewer[.liked] == true
    }
    #expect(await gate.count() >= baselineCalls + 2)
    #expect(model.anchorAliases == ["entry-duplicate": "entry-direct"])

    // 2. Skipped previousContentRevision (jumping over an intermediate revision) falls back to
    //    full prepare instead of trusting the incremental delta.
    model.observation?.cancel()
    model.observation = nil
    let callsBeforeSkip = await gate.count()
    let installedBeforeSkip = try #require(model.projectedSnapshot)
    let projector = try #require(model.projector as? TimelineProjector)
    _ = try await store.confirmPostInteraction(
      .bookmark, value: true, outcome: .applied, post: PostIdentity(postID: "p1"), account: owner)
    let intermediate = try await store.snapshot(binding)
    _ = try await store.confirmPostInteraction(
      .like, value: false, outcome: .applied, post: PostIdentity(postID: "p1"), account: owner)
    let skipped = try await store.snapshot(binding)
    #expect(skipped.postInteractionDelta?.previousContentRevision == intermediate.contentRevision)
    #expect(intermediate.contentRevision != installedBeforeSkip.contentRevision)
    let skippedRaw = try await projector.project(skipped, filters: .empty)
    try await model.prepareAndAccept(
      skipped, rows: skippedRaw, token: model.renderingID,
      sequence: model.acceptedSequence + 100, filterRevision: model.filterRevision)
    #expect(await gate.count() == callsBeforeSkip + 1)
    #expect(post(in: model, entryID: "entry-direct")?.viewer[.liked] == false)
    #expect(post(in: model, entryID: "entry-direct")?.viewer[.bookmarked] == true)

    // 3. Stopping the page ignores any subsequent prepareAndAccept using the retired token.
    let staleToken = model.renderingID
    let callsBeforeStop = await gate.count()
    model.stop()
    try await model.prepareAndAccept(
      skipped, rows: skippedRaw, token: staleToken, sequence: 9_999, filterRevision: 0)
    #expect(model.rows.isEmpty)
    #expect(await gate.count() == callsBeforeStop)
  }

  @Test func incrementalHomePreparationRejectsStructuralAndMetadataAmbiguities() async throws {
    let store = TimelineStore()
    let query = homeQuery()
    let binding = try await store.bind(slotID: UUID(), query: query, account: owner)
    try await commit(seedBatch(for: query), into: store, binding: binding)
    let previous = try await store.snapshot(binding)
    let projector = TimelineProjector()
    let previousRaw = try await projector.project(previous, filters: .empty)
    let options = ReadingProjectionOptions(
      hideRecommendedFollows: true, deduplicate: true, hiddenPostTypes: [])
    let feedKeywords = try KeywordFilterList(text: "mute-me").makeMatcher()
    let hardLabor = HardLaborHandleMatcher(handles: ["listed_bot"])
    let basePresentation = try await TimelinePresentation.prepare(
      TimelinePresentationInput(
        snapshot: previous, rawRows: previousRaw, previousRows: [], previousLocalRows: [],
        previousState: nil, newPostEntries: [], noticeDismissed: false, options: options,
        searchText: "", feedKeywords: feedKeywords, replyKeywords: .empty, hardLabor: hardLabor))

    _ = try await store.confirmPostInteraction(
      .like, value: true, outcome: .applied, post: PostIdentity(postID: "p1"), account: owner)
    let next = try await store.snapshot(binding)
    let nextRaw = try await projector.project(next, filters: .empty)

    // Metadata guards in homePostInteractionDelta(from:to:).
    #expect(TimelinePresentation.homePostInteractionDelta(from: previous, to: next) != nil)

    var zeroPrev = next
    zeroPrev.postInteractionDelta = TimelinePostInteractionDelta(
      previousContentRevision: 0, post: PostIdentity(postID: "p1"))
    #expect(TimelinePresentation.homePostInteractionDelta(from: previous, to: zeroPrev) == nil)

    var skippedPrev = next
    skippedPrev.postInteractionDelta = TimelinePostInteractionDelta(
      previousContentRevision: previous.contentRevision + 5, post: PostIdentity(postID: "p1"))
    #expect(TimelinePresentation.homePostInteractionDelta(from: previous, to: skippedPrev) == nil)

    var deletedTarget = next
    deletedTarget.deletedPosts.insert(PostIdentity(postID: "p1"))
    #expect(
      TimelinePresentation.homePostInteractionDelta(from: previous, to: deletedTarget) == nil)

    var visibilityPosts = next.posts
    if let existing = visibilityPosts[PostIdentity(postID: "p1")] {
      var viewer = existing.viewer
      viewer.visibility = .unavailable("changed")
      visibilityPosts[PostIdentity(postID: "p1")] = PostProjection(
        post: existing.post, viewer: viewer, version: existing.version)
    }
    let visibilityChanged = TimelineSnapshot(
      binding: next.binding, state: next.state, posts: visibilityPosts, users: next.users,
      relationships: next.relationships, removedReposts: next.removedReposts,
      deletedPosts: next.deletedPosts, deletedLists: next.deletedLists,
      contentRevision: next.contentRevision, postInteractionDelta: next.postInteractionDelta)
    #expect(
      TimelinePresentation.homePostInteractionDelta(from: previous, to: visibilityChanged) == nil)

    func makeInput(
      previousRaw: [TimelineEntryRow] = previousRaw,
      raw: [TimelineEntryRow] = nextRaw,
      previousRows: [TimelineEntryRow] = basePresentation.rows,
      aliases: [String: String] = basePresentation.aliases,
      keyboardTargets: TimelineKeyboardTargets = basePresentation.keyboardTargets
    ) -> TimelineHomePostInteractionInput {
      TimelineHomePostInteractionInput(
        snapshot: next, previousState: previous.state, previousRawRows: previousRaw, rawRows: raw,
        previousRows: previousRows, rowIndices: basePresentation.indices,
        rowIDs: basePresentation.ids, anchorAliases: aliases,
        keyboardTargets: keyboardTargets, options: options,
        feedKeywords: feedKeywords, replyKeywords: .empty, hardLabor: hardLabor)
    }

    // Valid baseline succeeds.
    let valid = try await TimelinePresentation.prepareHomePostInteraction(makeInput())
    #expect(valid?.updates.count == 3)
    #expect(valid?.stateChanged == false)
    #expect(valid?.updates[0].keyboardModuleTarget == nil)
    #expect(valid?.updates[1].keyboardModuleTarget == nil)
    #expect(valid?.updates[2].keyboardModuleTarget == .init(postIndex: 0, routeIndex: 0))

    // Row count mismatch falls back.
    #expect(
      try await TimelinePresentation.prepareHomePostInteraction(
        makeInput(raw: Array(nextRaw.dropLast()))) == nil)

    // Reordered raw rows fall back.
    var reordered = nextRaw
    reordered.swapAt(0, 1)
    #expect(
      try await TimelinePresentation.prepareHomePostInteraction(makeInput(raw: reordered)) == nil)

    // Duplicate entry identity in raw rows falls back.
    var duplicatePrev = previousRaw
    var duplicateNext = nextRaw
    duplicatePrev.append(previousRaw[0])
    duplicateNext.append(nextRaw[0])
    #expect(
      try await TimelinePresentation.prepareHomePostInteraction(
        makeInput(previousRaw: duplicatePrev, raw: duplicateNext)) == nil)

    // Missing deduplication alias for a changed hidden duplicate falls back.
    #expect(
      try await TimelinePresentation.prepareHomePostInteraction(makeInput(aliases: [:])) == nil)

    // Newly hidden row (text suddenly matches feed keyword) falls back.
    var newlyHidden = nextRaw
    if case .post(let p) = newlyHidden[0].children[0].content {
      let mutated = PostRowModel(
        id: p.id, owner: p.owner, revision: p.revision + 1, author: p.author,
        text: AttributedString("now has mute-me keyword"), createdAt: p.createdAt, counts: p.counts,
        media: p.media, quote: p.quote, repostedBy: p.repostedBy, article: p.article,
        available: p.available, viewer: p.viewer)
      newlyHidden[0] = TimelineEntryRow(
        id: newlyHidden[0].id, pinned: newlyHidden[0].pinned,
        children: [TimelineChildRow(id: newlyHidden[0].children[0].id, content: .post(mutated))],
        occurrences: newlyHidden[0].occurrences, preservesContext: newlyHidden[0].preservesContext)
    }
    #expect(
      try await TimelinePresentation.prepareHomePostInteraction(makeInput(raw: newlyHidden)) == nil)

    // Changed post text (even without hiding) falls back so exposure contents stay exact.
    var textEdited = nextRaw
    if case .post(let p) = textEdited[0].children[0].content {
      let edited = PostRowModel(
        id: p.id, owner: p.owner, revision: p.revision + 1, author: p.author,
        text: AttributedString("Different visible text"), createdAt: p.createdAt, counts: p.counts,
        media: p.media, quote: p.quote, repostedBy: p.repostedBy, article: p.article,
        available: p.available, viewer: p.viewer)
      textEdited[0] = TimelineEntryRow(
        id: textEdited[0].id, pinned: textEdited[0].pinned,
        children: [TimelineChildRow(id: textEdited[0].children[0].id, content: .post(edited))],
        occurrences: textEdited[0].occurrences, preservesContext: textEdited[0].preservesContext)
    }
    #expect(
      try await TimelinePresentation.prepareHomePostInteraction(makeInput(raw: textEdited)) == nil)

    // Mismatched installed row falls back.
    var tamperedInstalled = basePresentation.rows
    tamperedInstalled[0] = nextRaw[0]
    #expect(
      try await TimelinePresentation.prepareHomePostInteraction(
        makeInput(previousRows: tamperedInstalled)) == nil)

    // Missing or mismatched module keyboard targets for a changed row fall back.
    #expect(
      try await TimelinePresentation.prepareHomePostInteraction(
        makeInput(keyboardTargets: .empty)) == nil)
    var wrongModuleTarget = basePresentation.keyboardTargets
    wrongModuleTarget.set(.init(postIndex: 0, routeIndex: 1), at: 2)
    #expect(
      try await TimelinePresentation.prepareHomePostInteraction(
        makeInput(keyboardTargets: wrongModuleTarget)) == nil)
  }
}
