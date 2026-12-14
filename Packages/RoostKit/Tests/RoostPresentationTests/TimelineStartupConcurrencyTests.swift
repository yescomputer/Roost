import Dispatch
import Foundation
import RoostApplication
import RoostDomain
import RoostIdentity
import RoostText
import Synchronization
import Testing

@testable import RoostPersistence
@testable import RoostUI

@Suite struct TimelineStartupConcurrencyTests {
  private let account = AccountRef(id: AccountID(userID: "startup-account"), sessionGeneration: 1)

  private func seedCache(
    _ cache: TimelineFileCache,
    query: QueryIdentity,
    entries items: [(entryID: String, postID: String, text: String)],
    viewport: ViewportAnchor? = nil
  ) async throws {
    let store = TimelineStore()
    let binding = try await store.bind(slotID: UUID(), query: query, account: account)
    let ticket = try await store.begin(.refresh, binding: binding)
    var posts: [PostPatch] = []
    var entries: [TimelineEntry] = []
    for (index, item) in items.enumerated() {
      let postID = PostIdentity(postID: item.postID)
      var patch = PostPatch(id: postID)
      patch.content = .value(
        .plain(
          TextDocument(
            rawText: item.text, textRevision: "\(item.postID)-rev", indexUnit: .utf16)))
      posts.append(patch)
      entries.append(
        TimelineEntry(
          id: EntryIdentity(query: query, entryID: item.entryID),
          sortIndex: String(1000 - index),
          content: .item(.post(.present(postID), repost: nil))))
    }
    var delta = EntityDelta()
    delta.posts = posts
    try await store.commit(
      NormalizedBatch(
        entities: delta,
        patch: TimelinePatch(
          query: query, direction: .refresh, instructions: [.clear, .add(entries)]), issues: []),
      ticket: ticket,
      lease: RequestLease(
        credential: CredentialRef(account: account, audience: .xWeb, mode: .cookie, revision: 1),
        queryGeneration: ticket.generation))
    if let viewport {
      try await store.setViewport(viewport, binding: binding)
    }
    let writeTicket = try await cache.prepareWrite(query: binding.query, owner: binding.account)
    try await cache.write(store.archive(binding), ticket: writeTicket)
    await store.unbind(binding)
  }

  @Test(.timeLimit(.minutes(1))) @MainActor
  func backgroundOpenAndCacheRestoreProceedWhileMainActorIsSynchronouslyOccupied() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root)
    let query = QueryIdentity(account: account.id, timeline: .home, sort: "ranked")
    let savedViewport = ViewportAnchor(entryID: "entry-1", offset: 42)
    try await seedCache(
      cache, query: query,
      entries: [
        ("entry-0", "post-0", "Cached zero"),
        ("entry-1", "post-1", "Cached one"),
        ("entry-2", "post-2", "Cached two"),
      ],
      viewport: savedViewport)

    let preparedOffMainActor = DispatchSemaphore(value: 0)
    let store = TimelineStore()
    let reader = TimelineReader(
      store: store, cache: cache, source: UnconfiguredTimelineDataSource())
    let model = TimelinePageModel(
      projector: TimelineProjector(),
      prepare: { input in
        let value = try await TimelinePresentation.prepare(input)
        if !value.rows.isEmpty {
          preparedOffMainActor.signal()
        }
        return value
      })

    model.start(query: query, account: account, reader: reader, refresh: false)
    #expect(model.phase == .opening)
    #expect(model.rows.isEmpty)

    // Hold the MainActor synchronously without yielding: open, cache.read, replay, snapshots,
    // projection, and presentation preparation must all complete off the MainActor.
    #expect(waitSynchronously(preparedOffMainActor) == .success)
    #expect(model.phase == .opening)
    #expect(model.rows.isEmpty)

    await expectObservation { model.phase == .ready }
    #expect(model.cacheState == .fresh)
    #expect(model.acceptedFilterRevision == 0)
    #expect(model.rows.map(\.id.entryID) == ["entry-0", "entry-1", "entry-2"])
    #expect(model.state?.viewport == savedViewport)
    #expect(await store.bindingCount == 1)

    await model.stop()?.value
    #expect(await store.bindingCount == 0)
  }

  @Test(.timeLimit(.minutes(1))) @MainActor
  func stopBeforeInstallDiscardsBindingWithoutLeakingOrOverwritingSavedViewport() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let writes = Mutex(0)
    let cache = try TimelineFileCache(
      root: root, policy: .standard,
      writer: AtomicCacheFile(stage: { data, url in
        writes.withLock { $0 += 1 }
        try AtomicCacheFile.writeStage(data, url, synchronize: nil)
      }))
    let query = QueryIdentity(account: account.id, timeline: .home, sort: "ranked")
    let savedViewport = ViewportAnchor(entryID: "entry-1", offset: 42)
    try await seedCache(
      cache, query: query,
      entries: [
        ("entry-0", "post-0", "Cached zero"),
        ("entry-1", "post-1", "Cached one"),
      ],
      viewport: savedViewport)
    let writesAfterSeed = writes.withLock { $0 }

    let preparedBeforeStop = DispatchSemaphore(value: 0)
    let store = TimelineStore()
    let reader = TimelineReader(
      store: store, cache: cache, source: UnconfiguredTimelineDataSource())
    let model = TimelinePageModel(
      projector: TimelineProjector(),
      prepare: { input in
        let value = try await TimelinePresentation.prepare(input)
        if !value.rows.isEmpty {
          preparedBeforeStop.signal()
        }
        return value
      })

    model.start(query: query, account: account, reader: reader, refresh: false)
    let startupTask = try #require(model.startup)
    #expect(waitSynchronously(preparedBeforeStop) == .success)

    // Stop synchronously before the MainActor installs the already-opened and restored binding.
    let closing = model.stop()
    #expect(closing == nil)
    #expect(model.phase == .idle)
    #expect(model.rows.isEmpty)
    #expect(model.state == nil)

    await startupTask.value
    #expect(await store.bindingCount == 0)
    #expect(writes.withLock { $0 } == writesAfterSeed)
    #expect(model.phase == .idle)
    #expect(model.rows.isEmpty)
    #expect(model.state == nil)

    if case .hit(let archive, _) = try await cache.read(query: query, owner: account) {
      #expect(archive.viewport == savedViewport)
    } else {
      Issue.record("Expected cached archive to remain intact")
    }
  }

  @Test(.timeLimit(.minutes(1))) @MainActor
  func rapidReplacementAndSameQueryReopenPreserveLatestQueryAndViewportOffMainActor() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root)
    let firstQuery = QueryIdentity(account: account.id, timeline: .home, sort: "ranked")
    let secondQuery = QueryIdentity(account: account.id, timeline: .home, sort: "latest")
    try await seedCache(
      cache, query: firstQuery,
      entries: [("q1-0", "p1-0", "First zero"), ("q1-1", "p1-1", "First one")],
      viewport: ViewportAnchor(entryID: "q1-1", offset: 11))
    try await seedCache(
      cache, query: secondQuery,
      entries: [("q2-0", "p2-0", "Second zero"), ("q2-1", "p2-1", "Second one")],
      viewport: ViewportAnchor(entryID: "q2-1", offset: 22))

    let pendingSignal = Mutex<(query: QueryIdentity, semaphore: DispatchSemaphore)?>(nil)
    let store = TimelineStore()
    let reader = TimelineReader(
      store: store, cache: cache, source: UnconfiguredTimelineDataSource())
    let model = TimelinePageModel(
      projector: TimelineProjector(),
      prepare: { input in
        let value = try await TimelinePresentation.prepare(input)
        let semaphore = pendingSignal.withLock { state -> DispatchSemaphore? in
          guard let current = state, current.query == input.snapshot.binding.query,
            !value.rows.isEmpty
          else { return nil }
          state = nil
          return current.semaphore
        }
        semaphore?.signal()
        return value
      })

    let firstPrepared = DispatchSemaphore(value: 0)
    pendingSignal.withLock { $0 = (firstQuery, firstPrepared) }
    model.start(query: firstQuery, account: account, reader: reader, refresh: false)
    let firstStartup = try #require(model.startup)
    #expect(waitSynchronously(firstPrepared) == .success)

    // Replace with secondQuery before firstQuery can install on the MainActor.
    let secondPrepared = DispatchSemaphore(value: 0)
    pendingSignal.withLock { $0 = (secondQuery, secondPrepared) }
    model.start(query: secondQuery, account: account, reader: reader, refresh: false)
    #expect(waitSynchronously(secondPrepared) == .success)

    await firstStartup.value
    await expectObservation { model.phase == .ready && model.rows.count == 2 }
    #expect(model.owns(query: secondQuery, account: account))
    #expect(model.rows.map(\.id.entryID) == ["q2-0", "q2-1"])
    #expect(model.state?.viewport == ViewportAnchor(entryID: "q2-1", offset: 22))
    #expect(await store.bindingCount == 1)

    // Scroll secondQuery to a new anchor, then immediately reopen the same query while blocking
    // the MainActor: pendingCloses must save the new viewport before restore reads it.
    let targetRow = model.rows[0].id
    model.visibleEntries([targetRow], renderingID: model.renderingID)
    model.recordContentPosition(targetRow, y: 200, renderingID: model.renderingID)
    model.recordScrollOffset(277, renderingID: model.renderingID, normalizedOffset: 277)
    let updatedViewport = ViewportAnchor(entryID: "q2-0", offset: 77)
    #expect(model.currentViewport == updatedViewport)

    let reopenedPrepared = DispatchSemaphore(value: 0)
    pendingSignal.withLock { $0 = (secondQuery, reopenedPrepared) }
    model.start(query: secondQuery, account: account, reader: reader, refresh: false)
    #expect(waitSynchronously(reopenedPrepared) == .success)

    await expectObservation { model.phase == .ready && model.rows.count == 2 }
    #expect(model.state?.viewport == updatedViewport)
    #expect(await store.bindingCount == 1)

    await model.stop()?.value
    #expect(await store.bindingCount == 0)
  }

  @Test(.timeLimit(.minutes(1))) @MainActor
  func filterChangeDuringOpeningReprojectsRestoredSnapshotUnderNewRules() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root)
    let query = QueryIdentity(account: account.id, timeline: .home, sort: "ranked")
    try await seedCache(
      cache, query: query,
      entries: [
        ("keep-entry", "keep-post", "Keep this post"),
        ("mute-entry", "mute-post", "Mute this post"),
      ])

    let initialPrepared = DispatchSemaphore(value: 0)
    let signaled = Mutex(false)
    let store = TimelineStore()
    let reader = TimelineReader(
      store: store, cache: cache, source: UnconfiguredTimelineDataSource())
    let model = TimelinePageModel(
      projector: TimelineProjector(),
      prepare: { input in
        let value = try await TimelinePresentation.prepare(input)
        let shouldSignal = signaled.withLock { already -> Bool in
          guard !already, value.rows.count == 2 else { return false }
          already = true
          return true
        }
        if shouldSignal { initialPrepared.signal() }
        return value
      })

    model.start(query: query, account: account, reader: reader, refresh: false)
    let startupTask = try #require(model.startup)
    #expect(waitSynchronously(initialPrepared) == .success)

    // Update filters synchronously before the initial prepared presentation installs.
    let hidden = try FilterRuleSet.compile([
      FilterRule(
        id: "mute", order: 0, expression: FilterExpression(kind: .keyword, source: "Mute this"))
    ]).get()
    model.applyFilters(
      TimelineFilters(account: account.id, revision: 1, rules: hidden, settled: true))

    await expectObservation { model.phase == .ready && model.acceptedFilterRevision == 1 }
    await startupTask.value
    #expect(model.startup == nil)
    #expect(model.observation != nil)
    #expect(model.rows.map(\.id.entryID) == ["keep-entry"])
    #expect(await store.bindingCount == 1)

    // After fallback replay on the independent observer, subsequent stream updates still arrive.
    let binding = try #require(model.binding)
    try await commitRefresh(
      in: store, binding: binding,
      entries: [
        ("live-keep", "live-keep-post", "Keep this live post"),
        ("live-mute", "live-mute-post", "Mute this live post"),
      ])
    await expectObservation { model.rows.map(\.id.entryID) == ["live-keep"] }

    await model.stop()?.value
    #expect(await store.bindingCount == 0)
  }

  @Test(.timeLimit(.minutes(1))) @MainActor
  func startupTaskCompletesWhileIndependentObserverProcessesSubsequentSnapshots() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root)
    let query = QueryIdentity(account: account.id, timeline: .home, sort: "ranked")
    try await seedCache(
      cache, query: query,
      entries: [
        ("entry-0", "post-0", "Cached zero"),
        ("entry-1", "post-1", "Cached one"),
      ])

    let store = TimelineStore()
    let reader = TimelineReader(
      store: store, cache: cache, source: UnconfiguredTimelineDataSource())
    let model = TimelinePageModel()

    model.start(query: query, account: account, reader: reader, refresh: false)
    let startupTask = try #require(model.startup)

    await expectObservation { model.phase == .ready && model.rows.count == 2 }
    await startupTask.value
    #expect(model.startup == nil)
    #expect(model.observation != nil)
    #expect(model.rows.map(\.id.entryID) == ["entry-0", "entry-1"])

    let binding = try #require(model.binding)
    try await commitRefresh(
      in: store, binding: binding, entries: [("entry-2", "post-2", "Refreshed live")])
    await expectObservation { model.rows.map(\.id.entryID) == ["entry-2"] }

    try await commitRefresh(in: store, binding: binding, entries: [])
    await expectObservation { model.rows.isEmpty }

    await model.stop()?.value
    #expect(await store.bindingCount == 0)
  }

  private func commitRefresh(
    in store: TimelineStore,
    binding: TimelineBinding,
    entries items: [(entryID: String, postID: String, text: String)]
  ) async throws {
    let ticket = try await store.begin(.refresh, binding: binding)
    var posts: [PostPatch] = []
    var entries: [TimelineEntry] = []
    for (index, item) in items.enumerated() {
      let postID = PostIdentity(postID: item.postID)
      var patch = PostPatch(id: postID)
      patch.content = .value(
        .plain(
          TextDocument(
            rawText: item.text, textRevision: "\(item.postID)-rev", indexUnit: .utf16)))
      posts.append(patch)
      entries.append(
        TimelineEntry(
          id: EntryIdentity(query: binding.query, entryID: item.entryID),
          sortIndex: String(1000 - index),
          content: .item(.post(.present(postID), repost: nil))))
    }
    var delta = EntityDelta()
    delta.posts = posts
    let instructions: [TimelineInstruction] = entries.isEmpty ? [.clear] : [.clear, .add(entries)]
    try await store.commit(
      NormalizedBatch(
        entities: delta,
        patch: TimelinePatch(
          query: binding.query, direction: .refresh, instructions: instructions), issues: []),
      ticket: ticket,
      lease: RequestLease(
        credential: CredentialRef(account: account, audience: .xWeb, mode: .cookie, revision: 1),
        queryGeneration: ticket.generation))
  }
  @Test(.timeLimit(.minutes(1))) @MainActor
  func stopReleasesReaderOwnedProjectorFiltersAndMemosAndReopensCleanly() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root)
    let query = QueryIdentity(account: account.id, timeline: .home, sort: "ranked")
    try await seedCache(
      cache, query: query,
      entries: [("entry-1", "post-1", "Cached post"), ("entry-2", "post-2", "A feed-hidden post")])

    let store = TimelineStore()
    let model = TimelinePageModel()
    #expect(model.ownedProjector == nil)

    let rules = try FilterRuleSet.compile([
      FilterRule(
        id: "mute", order: 0, expression: FilterExpression(kind: .keyword, source: "forbidden"))
    ]).get()
    let feedKeywords = try KeywordFilterList(text: "feed-hidden").makeMatcher()
    let replyKeywords = try KeywordFilterList(text: "reply-hidden").makeMatcher()
    let hardLabor = HardLaborHandleMatcher(handles: ["blocked_user"])
    let activeFilters = TimelineFilters(
      account: account.id, revision: 1, rules: rules, settled: true,
      feedKeywords: feedKeywords, replyKeywords: replyKeywords, hardLabor: hardLabor)

    weak var activeReader: TimelineReader?
    func startWithFreshReader(filters: TimelineFilters) {
      let reader = TimelineReader(
        store: store, cache: cache, source: UnconfiguredTimelineDataSource())
      activeReader = reader
      model.start(
        query: query, account: account, reader: reader, refresh: false, filters: filters)
    }

    startWithFreshReader(filters: activeFilters)
    do {
      let startupTask = model.startup
      await expectObservation {
        model.phase == .ready && model.rows.map(\.id.entryID) == ["entry-1"]
      }
      await startupTask?.value
    }

    weak let firstProjector = model.ownedProjector
    #expect(firstProjector != nil)
    #expect(activeReader != nil)

    do {
      let observer = try #require(model.observation)
      let closing = model.stop()
      await closing?.value
      await observer.value
    }

    #expect(model.phase == .idle && model.rows.isEmpty && model.state == nil)
    #expect(activeReader == nil)
    #expect(firstProjector == nil)
    #expect(await store.bindingCount == 0)

    // Reopening the same default model allocates a fresh owned projector and restores cleanly,
    // without the keyword filters of the earlier opening.
    startWithFreshReader(filters: .none)
    do {
      let startupTask = model.startup
      await expectObservation { model.phase == .ready && model.rows.count == 2 }
      await startupTask?.value
    }
    weak let secondProjector = model.ownedProjector
    #expect(model.rows.map(\.id.entryID) == ["entry-1", "entry-2"])
    #expect(secondProjector != nil)
    #expect(activeReader != nil)
    #expect(await store.bindingCount == 1)

    do {
      let observer = try #require(model.observation)
      let closing = model.stop()
      await closing?.value
      await observer.value
    }
    #expect(model.ownedProjector == nil)
    #expect(activeReader == nil)
    #expect(secondProjector == nil)
    #expect(await store.bindingCount == 0)
  }

  /// Projects every entry as a notification row, so both row-derived lookups have content.
  private struct NotificationRowProjector: TimelineProjecting {
    func project(_ snapshot: TimelineSnapshot, filters: FilterRuleSet) async throws
      -> [TimelineEntryRow]
    {
      snapshot.state.entries.map { entry in
        TimelineEntryRow(
          id: entry.id, pinned: false,
          children: [
            TimelineChildRow(
              id: entry.id.entryID,
              content: .notification(AttributedString(entry.id.entryID), target: nil))
          ],
          occurrences: [], notificationSources: ["wire-" + entry.id.entryID])
      }
    }
  }

  @Test(.timeLimit(.minutes(1))) @MainActor
  func mediaSectionsAndNotificationSourcesFollowRowChangesAndReopening() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root)
    let query = QueryIdentity(account: account.id, timeline: .home, sort: "ranked")
    try await seedCache(cache, query: query, entries: [("entry-1", "post-1", "Cached post")])

    let store = TimelineStore()
    let reader = TimelineReader(
      store: store, cache: cache, source: UnconfiguredTimelineDataSource())
    let model = TimelinePageModel(projector: NotificationRowProjector())
    func lookups(_ entryID: String) -> (sections: [String], sources: [String]) {
      (
        model.mediaSections(model.rows, settings: nil).map(\.id.entryID),
        model.notificationSourceIDs(for: [entryID], in: model.rows)
      )
    }

    model.start(query: query, account: account, reader: reader, refresh: false)
    await expectObservation { model.phase == .ready && model.rows.count == 1 }
    #expect(lookups("entry-1") == (["entry-1"], ["wire-entry-1"]))
    #expect(lookups("entry-1") == (["entry-1"], ["wire-entry-1"]))

    // The same number of different rows is not answered from the earlier rows.
    let binding = try #require(model.binding)
    try await commitRefresh(
      in: store, binding: binding, entries: [("entry-2", "post-2", "Refreshed post")])
    await expectObservation { model.rows.map(\.id.entryID) == ["entry-2"] }
    #expect(lookups("entry-2") == (["entry-2"], ["wire-entry-2"]))
    #expect(model.notificationSourceIDs(for: ["entry-1"], in: model.rows).isEmpty)

    // After stop the page shows nothing, and reopening on other rows answers for those only.
    await model.stop()?.value
    #expect(model.rows.isEmpty && lookups("entry-2") == ([], []))
    #expect(await store.bindingCount == 0)

    let otherCache = try TimelineFileCache(root: root.appendingPathComponent("reopened"))
    try await seedCache(otherCache, query: query, entries: [("entry-3", "post-3", "Reopened")])
    let otherStore = TimelineStore()
    let otherReader = TimelineReader(
      store: otherStore, cache: otherCache, source: UnconfiguredTimelineDataSource())
    model.start(query: query, account: account, reader: otherReader, refresh: false)
    await expectObservation { model.phase == .ready && model.rows.map(\.id.entryID) == ["entry-3"] }
    #expect(lookups("entry-3") == (["entry-3"], ["wire-entry-3"]))
    #expect(model.notificationSourceIDs(for: ["entry-2"], in: model.rows).isEmpty)
    await model.stop()?.value
    #expect(await otherStore.bindingCount == 0)
  }

  @Test(.timeLimit(.minutes(1))) @MainActor
  func stopPreservesExternallyInjectedProjectorOwnership() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root)
    let query = QueryIdentity(account: account.id, timeline: .home, sort: "ranked")
    try await seedCache(cache, query: query, entries: [("entry-1", "post-1", "Cached post")])

    let store = TimelineStore()
    let reader = TimelineReader(
      store: store, cache: cache, source: UnconfiguredTimelineDataSource())
    let externalProjector = TimelineProjector()
    let model = TimelinePageModel(projector: externalProjector)
    #expect(model.ownedProjector == nil)

    model.start(query: query, account: account, reader: reader, refresh: false)
    await expectObservation { model.phase == .ready && model.rows.count == 1 }
    #expect(model.ownedProjector == nil)
    #expect((model.projector as? TimelineProjector) === externalProjector)

    do {
      let observer = try #require(model.observation)
      let closing = model.stop()
      await closing?.value
      await observer.value
    }

    #expect(model.ownedProjector == nil)
    #expect((model.projector as? TimelineProjector) === externalProjector)

    model.start(query: query, account: account, reader: reader, refresh: false)
    await expectObservation { model.phase == .ready && model.rows.count == 1 }
    #expect(model.ownedProjector == nil)
    #expect((model.projector as? TimelineProjector) === externalProjector)

    await model.stop()?.value
    #expect(await store.bindingCount == 0)
  }
}
