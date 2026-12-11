public import Foundation
public import Observation
public import RoostApplication
import RoostDiagnostics
public import RoostDomain
public import RoostIdentity

/// Internal projection boundary for deterministic scheduling tests; production uses the same
/// protocol normalizer and projector actor as before.
nonisolated protocol TimelineProjecting: Sendable {
  func project(_ snapshot: TimelineSnapshot, filters: FilterRuleSet) async throws
    -> [TimelineEntryRow]
}
extension TimelineProjector: TimelineProjecting {}

public enum TimelinePagePhase: Sendable, Equatable { case idle, opening, ready, failed }

/// Decides whether returning to a page asks for new data. Only a page in an active scene whose
/// data is older than the threshold refreshes; nothing here schedules periodic requests.
public nonisolated struct TimelineRefreshGate: Sendable, Equatable {
  /// Matches the timeline cache's read freshness, so a fresh snapshot is never refetched.
  public let minimumAge: TimeInterval
  public init(minimumAge: TimeInterval = 300) {
    self.minimumAge = minimumAge.isFinite ? max(0, minimumAge) : 300
  }
  public func isStale(fetchedAt: Date?, now: Date) -> Bool {
    guard let fetchedAt else { return true }
    let age = now.timeIntervalSince(fetchedAt)
    // A clock set backwards cannot prove the data is recent.
    return age < 0 || age >= minimumAge
  }
}

/// Main-actor presentation controller for one timeline page. Separates background projection from
/// view installation so stale projections cannot overwrite a newer query, distinguishes cache
/// replay from prepend/append insertions so refreshes never blindly jump to the top, retains
/// existing rows on directional load failure with targeted retry state, and gates foreground
/// refreshes by snapshot age rather than background polling.
@MainActor @Observable
public final class TimelinePageModel {
  #if DEBUG
    @ObservationIgnored var debugProbeSink = DebugProbeSink()

    func recordScrollEvent(_ fields: @autoclosure () -> [String: String]) {
      guard let scroll = debugProbeSink.scroll else { return }
      scroll(fields())
    }
  #else
    func recordScrollEvent(_ fields: @autoclosure () -> [String: String]) {}
  #endif
  @ObservationIgnored var newPostEntries: Set<EntryIdentity> = []
  public internal(set) var hasNewPosts = false
  public internal(set) var newPostCount = 0
  /// A deliberate jump acknowledges this notice, without marking posts as read.
  func consumeNewPosts(renderingID: UUID) -> Bool {
    guard renderingID == self.renderingID, binding != nil, hasNewPosts else { return false }
    clearNewPostNotice()
    return true
  }
  public func clearNewPostNotice() {
    newPostEntries = []
    hasNewPosts = false
    newPostCount = 0
    noticeDismissedThroughSequence = projectionSequence
    presentationRevision = UUID()
  }
  /// Each post cell asks for its feedback here. It reads only the feedback index, so the page's
  /// other state changes do not redraw every cell, and finds its entry without a scan.
  public func feedbackContext(entry: EntryIdentity, child: String?) -> (
    FeedbackPosition, TimelineFeedback
  )? {
    guard let binding, binding.query.timeline == .home, binding.query.sort == "ranked" else {
      return nil
    }
    access(keyPath: \.feedbackIndex)
    guard let generation = storedFeedbackIndex.generation,
      let tree = storedFeedbackIndex.tree(entry: entry, child: child)
    else { return nil }
    return (
      FeedbackPosition(
        binding: binding, generation: generation, entryID: entry.entryID, childID: child),
      tree
    )
  }
  @ObservationIgnored var storedFeedbackIndex = TimelineFeedbackIndex()
  /// Observed through `feedbackContext`; replaced only when a tree or the generation changed.
  var feedbackIndex: TimelineFeedbackIndex {
    access(keyPath: \.feedbackIndex)
    return storedFeedbackIndex
  }
  func updateFeedbackIndex(_ state: TimelineState?, query: QueryIdentity?) {
    let next =
      if let state, let query, query.timeline == .home, query.sort == "ranked" {
        TimelineFeedbackIndex(state)
      } else {
        TimelineFeedbackIndex()
      }
    guard next != storedFeedbackIndex else { return }
    withMutation(keyPath: \.feedbackIndex) { storedFeedbackIndex = next }
  }
  public func trendPosition(entry: EntryIdentity, child: String?) -> FeedbackPosition? {
    guard let binding, let state,
      [.explore, .exploreSegment, .newsStory].contains(binding.query.timeline),
      entry.query == binding.query
    else { return nil }
    return FeedbackPosition(
      binding: binding, generation: state.generation, entryID: entry.entryID, childID: child)
  }
  // Equality for these page-sized values is computed by the worker. Explicit mutation avoids
  // the Observable macro's Equatable setter repeating the deep comparison on the main actor.
  @ObservationIgnored var displayedRows: [TimelineEntryRow] = []
  public var rows: [TimelineEntryRow] {
    access(keyPath: \.rows)
    return displayedRows
  }
  /// Counts each change of `rows`, so a view can follow them without comparing the pages.
  @ObservationIgnored var storedRowsRevision: UInt64 = 0
  public var rowsRevision: UInt64 {
    access(keyPath: \.rows)
    return storedRowsRevision
  }
  @ObservationIgnored var storedLocalRowsRevision: UInt64 = 0
  /// Read with `rows`, which they were worked out from.
  @ObservationIgnored var displayedFacts = TimelinePageFacts()
  var facts: TimelinePageFacts {
    access(keyPath: \.rows)
    return displayedFacts
  }
  @ObservationIgnored private var mediaSectionsMemo:
    (key: MediaSectionsKey, sections: [ProfileMediaGridSection])?
  private struct MediaSectionsKey: Equatable {
    let rows: UInt64
    let localRows: UInt64
    let count: Int
    let settings: SensitiveMediaSettings?
  }
  /// `ProfileMediaGridSection.sections` of rows this page shows, kept until they change.
  func mediaSections(_ rows: [TimelineEntryRow], settings: SensitiveMediaSettings?)
    -> [ProfileMediaGridSection]
  {
    guard !rows.isEmpty else { return [] }
    let key = MediaSectionsKey(
      rows: storedRowsRevision, localRows: storedLocalRowsRevision, count: rows.count,
      settings: settings)
    if let memo = mediaSectionsMemo, memo.key == key { return memo.sections }
    let sections = ProfileMediaGridSection.sections(rows, settings: settings)
    mediaSectionsMemo = (key, sections)
    return sections
  }
  @ObservationIgnored private var notificationSourcesMemo:
    (rows: UInt64, localRows: UInt64, count: Int, byEntryID: [String: [String]])?
  /// Maps each notification row's `entryID` to the wire notification source IDs it represents,
  /// built once per rows revision so scroll visibility updates only touch visible entries.
  func notificationSourceIDs(
    for visibleEntryIDs: [String], in rows: [TimelineEntryRow]
  ) -> [String] {
    guard !visibleEntryIDs.isEmpty, !rows.isEmpty else { return [] }
    let index: [String: [String]]
    if let memo = notificationSourcesMemo,
      memo.rows == storedRowsRevision,
      memo.localRows == storedLocalRowsRevision,
      memo.count == rows.count
    {
      index = memo.byEntryID
    } else {
      var built: [String: [String]] = [:]
      built.reserveCapacity(rows.count)
      for row in rows {
        guard
          row.children.contains(where: {
            if case .notification = $0.content { true } else { false }
          })
        else { continue }
        built[row.id.entryID] =
          row.notificationSources.isEmpty ? [row.id.entryID] : row.notificationSources
      }
      notificationSourcesMemo = (storedRowsRevision, storedLocalRowsRevision, rows.count, built)
      index = built
    }
    var result: [String] = []
    for entryID in visibleEntryIDs {
      if let sources = index[entryID] {
        result.append(contentsOf: sources)
      }
    }
    return result
  }
  public internal(set) var containsOwnerHeader = false
  public internal(set) var containsAvailableProfileOwner = false
  public internal(set) var containsPost = false
  public internal(set) var hasFilteredReplies = false
  public internal(set) var detailDeletedByYou = false
  @ObservationIgnored var displayedState: TimelineState?
  public var state: TimelineState? {
    access(keyPath: \.state)
    return displayedState
  }
  public internal(set) var phase: TimelinePagePhase = .idle
  public internal(set) var cacheState: TimelineCacheState = .missing
  public internal(set) var cacheSaveResult: TimelineCacheSaveResult?
  public var cacheWriteFailed: Bool { cacheSaveResult == .oversized || cacheSaveResult == .failed }
  public internal(set) var localSearchText = ""
  /// The unfiltered projection remains mounted while local search uses a separate result list.
  @ObservationIgnored var displayedLocalRows: [TimelineEntryRow] = []
  public var localSearchRows: [TimelineEntryRow] {
    access(keyPath: \.localSearchRows)
    return displayedLocalRows
  }
  public internal(set) var loadedLocalPostCount = 0
  public internal(set) var matchingLocalPostCount = 0
  public var isSearchingLoadedPosts: Bool {
    !localSearchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }
  public internal(set) var focus = TimelineKeyboardFocus()
  public internal(set) var acceptedFilterRevision: UInt64?
  public var historyWriteFailed: Bool { exposure?.failed ?? false }
  @ObservationIgnored var exposure: TimelineExposure?
  var input: QueryIdentity?
  var owner: AccountRef?
  @ObservationIgnored public internal(set) var renderingID = UUID()
  @ObservationIgnored var reader: TimelineReader?
  @ObservationIgnored var binding: TimelineBinding?
  @ObservationIgnored var startup: Task<Void, Never>?
  @ObservationIgnored var observation: Task<Void, Never>?
  var jobs: [LoadDirection: Job] = [:]
  let cooldown = LocalRequestCooldown()
  @ObservationIgnored let projector: any TimelineProjecting
  @ObservationIgnored let preparePresentation:
    @Sendable (TimelinePresentationInput) async throws -> TimelinePresentation
  @ObservationIgnored var localPresentation: Task<Void, Never>?
  @ObservationIgnored var presentationRevision = UUID()
  @ObservationIgnored var presentationInputRevision = UUID()
  @ObservationIgnored var noticeDismissedThroughSequence: UInt64 = 0
  @ObservationIgnored var frames: [EntryIdentity: Double] = [:]
  @ObservationIgnored var contentPositions: [EntryIdentity: Double] = [:]
  @ObservationIgnored var visible: Set<EntryIdentity> = []
  @ObservationIgnored var rowIndices: [EntryIdentity: Int] = [:]
  @ObservationIgnored var rowIDs: [String: EntryIdentity] = [:]
  @ObservationIgnored var orderedRowIDs: [EntryIdentity] = []
  @ObservationIgnored var focalEntry: EntryIdentity?
  @ObservationIgnored var keyboardPosts: [EntryIdentity: PostRowModel] = [:]
  @ObservationIgnored var keyboardRoutes: [EntryIdentity: AppRoute] = [:]
  @ObservationIgnored var rowVersions: [EntryIdentity: UUID] = [:]
  @ObservationIgnored var localRowVersions: [EntryIdentity: UUID] = [:]
  @ObservationIgnored var firstVisible: EntryIdentity?
  @ObservationIgnored var viewportObservation: UInt64 = 0
  @ObservationIgnored public internal(set) var scrollOffset: Double = 0
  @ObservationIgnored var normalizedScrollOffset: Double?
  @ObservationIgnored var coveredViewport: ViewportAnchor?
  @ObservationIgnored var isViewportRetained = false
  @ObservationIgnored var pendingViewportCorrection: ViewportAnchor?
  /// A row a restore or correction put in place, with the scroll offset it was reached at.
  @ObservationIgnored var settledViewport: (anchor: ViewportAnchor, scrollOffset: Double)?
  @ObservationIgnored var pendingCloses: [QueryIdentity: (id: UUID, task: Task<Void, Never>)] = [:]
  @ObservationIgnored var viewportSaveTask: Task<Void, Never>?
  @ObservationIgnored var viewportSaveID: UUID?
  @ObservationIgnored var pendingViewportSave: ViewportSave?
  struct ViewportUpdate: Sendable {
    let anchor: ViewportAnchor?
    let observation: UInt64
  }
  struct ViewportSave {
    let reader: TimelineReader
    let binding: TimelineBinding
    let update: ViewportUpdate
  }
  @ObservationIgnored let refreshGate: TimelineRefreshGate
  @ObservationIgnored let now: () -> Date
  @ObservationIgnored var sceneActive = true
  public enum ReadReason: Sendable, Equatable { case initial, automatic, explicit, confirmation }
  /// Observed, so an empty page waiting for the scene to become active says it is loading.
  var pendingRefresh: ReadReason?
  @ObservationIgnored var automaticRefreshEnabled = true
  @ObservationIgnored var projectionOptions = ReadingProjectionOptions()
  @ObservationIgnored var rawRows: [TimelineEntryRow] = []
  @ObservationIgnored var anchorAliases: [String: String] = [:]
  /// A dismissed verification or an account stop must never reopen through scene or network
  /// recovery.
  @ObservationIgnored var automaticRefreshBlocked = false
  @ObservationIgnored var loadedContentOnly = false
  /// A reload asked for while the page was still opening; it runs once the snapshot is back.
  @ObservationIgnored var reloadWhenOpen = false
  @ObservationIgnored var requiredReadAfter: ContinuousClock.Instant?
  @ObservationIgnored var confirmedReadAfter: ContinuousClock.Instant?
  @ObservationIgnored var path = NetworkPathState.unknown
  /// Directions whose last read found no network path, with the path generation that read
  /// started under. Each reads once more after a newer usable path, never on a timer.
  @ObservationIgnored var awaitingPath: [LoadDirection: (generation: UInt64, reason: ReadReason)] =
    [:]
  @ObservationIgnored var filters = FilterRuleSet.empty
  @ObservationIgnored var feedKeywords = KeywordMatcher.empty
  @ObservationIgnored var replyKeywords = KeywordMatcher.empty
  @ObservationIgnored var hardLabor = HardLaborHandleMatcher.empty
  @ObservationIgnored var filterRevision: UInt64 = 0
  @ObservationIgnored var lastSnapshot: TimelineSnapshot?
  @ObservationIgnored var projectedSnapshot: TimelineSnapshot?
  /// Projections finish out of order when rules change mid-stream; only a newer one is shown.
  @ObservationIgnored var projectionSequence: UInt64 = 0
  @ObservationIgnored var acceptedSequence: UInt64 = 0
  struct Job {
    let id: UUID
    let task: Task<Void, Never>
    let reason: ReadReason
    let readNotBefore: ContinuousClock.Instant?
  }
  public init(
    refreshGate: TimelineRefreshGate = TimelineRefreshGate(), now: @escaping () -> Date = Date.init
  ) {
    self.refreshGate = refreshGate
    self.now = now
    projector = TimelineProjector()
    preparePresentation = TimelinePresentation.prepare
  }
  init(
    projector: any TimelineProjecting,
    prepare: @escaping @Sendable (TimelinePresentationInput) async throws -> TimelinePresentation =
      TimelinePresentation.prepare
  ) {
    self.projector = projector
    preparePresentation = prepare
    refreshGate = TimelineRefreshGate()
    now = Date.init
  }
  isolated deinit {
    startup?.cancel()
    observation?.cancel()
    localPresentation?.cancel()
    for job in jobs.values { job.task.cancel() }
    viewportSaveTask?.cancel()
    if let reader, let binding {
      let final = viewportUpdate()
      Task { await reader.close(binding, viewport: final?.anchor, observation: final?.observation) }
    }
  }
  public func owns(query: QueryIdentity, account: AccountRef) -> Bool {
    input == query && owner == account
  }
  public func start(
    query: QueryIdentity, account: AccountRef, reader: TimelineReader, refresh: Bool = true,
    seen: (any SeenStoring)? = nil, exposureActive: Bool = true, sceneActive: Bool = true,
    filters: TimelineFilters = .none, path: NetworkPathState = .unknown,
    automaticRefresh: Bool = true, projection: ReadingProjectionOptions = ReadingProjectionOptions()
  ) {
    stop()
    automaticRefreshEnabled = automaticRefresh
    projectionOptions = projection
    self.filters = filters.rules
    feedKeywords = filters.feedKeywords
    replyKeywords = filters.replyKeywords
    hardLabor = filters.hardLabor
    filterRevision = filters.revision
    self.sceneActive = sceneActive
    self.path = path
    self.reader = reader
    exposure = seen.map { TimelineExposure(owner: account, store: $0) }
    exposure?.setActive(exposureActive)
    input = query
    owner = account
    phase = .opening
    let token = renderingID
    let projector = self.projector
    // Each opening owns a fresh slot, so a delayed close cannot unbind a reopened page.
    let slot = UUID()
    startup = Task { @MainActor [weak self, reader, projector] in
      var opened: TimelineBinding?
      do {
        let binding = try await reader.open(slotID: slot, query: query, account: account)
        opened = binding
        try Task.checkCancellation()
        guard self?.install(binding, token: token) == true else {
          await reader.close(binding)
          return
        }
        let snapshots = try await reader.snapshots(binding)
        let observer = Task { @MainActor [weak self, projector] in
          do {
            for await snapshot in snapshots {
              guard let (sequence, filters, filterRevision) = self?.beginProjection(snapshot) else {
                return
              }
              let rows = try await projector.project(snapshot, filters: filters)
              try Task.checkCancellation()
              try await self?.prepareAndAccept(
                snapshot, rows: rows, token: token, sequence: sequence,
                filterRevision: filterRevision)
            }
          } catch {
            // The owner decides cancellation and page replacement.
          }
        }
        guard self?.installObserver(observer, token: token) == true else {
          observer.cancel()
          await reader.close(binding)
          return
        }
        if let pendingClose = self?.pendingCloses[query]?.task {
          await pendingClose.value
          try Task.checkCancellation()
        }
        let cache = try await reader.restore(binding)
        try Task.checkCancellation()
        self?.didRestore(cache, token: token, refresh: refresh)
      } catch {
        if let opened { await reader.close(opened) }
        self?.failedOpening(token)
      }
    }
  }
  @discardableResult
  public func stop() -> Task<Void, Never>? {
    let finalViewport = viewportUpdate()
    projectedSnapshot = nil
    localSearchText = ""
    withMutation(keyPath: \.localSearchRows) {
      displayedLocalRows = []
      storedLocalRowsRevision &+= 1
    }
    loadedLocalPostCount = 0
    matchingLocalPostCount = 0
    exposure?.finish()
    exposure = nil
    renderingID = UUID()
    startup?.cancel()
    startup = nil
    observation?.cancel()
    observation = nil
    localPresentation?.cancel()
    localPresentation = nil
    presentationRevision = UUID()
    presentationInputRevision = UUID()
    noticeDismissedThroughSequence = 0
    for job in jobs.values { job.task.cancel() }
    jobs.removeAll()
    viewportSaveTask?.cancel()
    viewportSaveTask = nil
    viewportSaveID = nil
    pendingViewportSave = nil
    let closing: Task<Void, Never>?
    if let reader, let binding {
      let query = binding.query
      let previous = pendingCloses[query]?.task
      let closeID = UUID()
      let task = Task { [weak self] in
        await previous?.value
        await reader.close(
          binding, viewport: finalViewport?.anchor, observation: finalViewport?.observation)
        await MainActor.run {
          if self?.pendingCloses[query]?.id == closeID {
            self?.pendingCloses.removeValue(forKey: query)
          }
        }
      }
      pendingCloses[query] = (closeID, task)
      closing = task
    } else {
      closing = nil
    }
    binding = nil
    withMutation(keyPath: \.rows) {
      displayedRows = []
      displayedFacts = TimelinePageFacts()
      storedRowsRevision &+= 1
    }
    containsOwnerHeader = false
    containsAvailableProfileOwner = false
    containsPost = false
    detailDeletedByYou = false
    rawRows = []
    anchorAliases = [:]
    newPostEntries = []
    hasNewPosts = false
    newPostCount = 0
    withMutation(keyPath: \.state) { displayedState = nil }
    updateFeedbackIndex(nil, query: nil)
    phase = .idle
    input = nil
    owner = nil
    cacheState = .missing
    cacheSaveResult = nil
    pendingRefresh = nil
    automaticRefreshBlocked = false
    loadedContentOnly = false
    reloadWhenOpen = false
    requiredReadAfter = nil
    confirmedReadAfter = nil
    cooldown.reset()
    awaitingPath.removeAll()
    focus = TimelineKeyboardFocus()
    acceptedFilterRevision = nil
    lastSnapshot = nil
    frames.removeAll()
    contentPositions.removeAll()
    visible.removeAll()
    rowIndices.removeAll()
    rowIDs.removeAll()
    orderedRowIDs.removeAll()
    focalEntry = nil
    hasFilteredReplies = false
    keyboardPosts.removeAll()
    keyboardRoutes.removeAll()
    rowVersions.removeAll()
    localRowVersions.removeAll()
    firstVisible = nil
    coveredViewport = nil
    isViewportRetained = false
    pendingViewportCorrection = nil
    settledViewport = nil
    viewportObservation = 0
    scrollOffset = 0
    normalizedScrollOffset = nil
    return closing
  }
  func install(_ binding: TimelineBinding, token: UUID) -> Bool {
    guard token == renderingID else { return false }
    self.binding = binding
    return true
  }
  func installObserver(_ task: Task<Void, Never>, token: UUID) -> Bool {
    guard token == renderingID else { return false }
    observation = task
    return true
  }
  func didRestore(_ cache: TimelineCacheState, token: UUID, refresh: Bool) {
    guard token == renderingID else { return }
    cacheState = cache
    phase = .ready
    startup = nil
    // A required reload can be queued either while visible or while covered. Returning
    // before restoration finishes must consume that intent even when the cache is fresh.
    if reloadWhenOpen || pendingRefresh != nil {
      let reason = reloadWhenOpen ? ReadReason.confirmation : (pendingRefresh ?? .confirmation)
      reloadWhenOpen = false
      pendingRefresh = sceneActive ? nil : reason
      if sceneActive { load(.refresh, reason: reason) }
      return
    }
    guard refresh, cache != .fresh else { return }
    let reason: ReadReason = cache == .stale ? .automatic : .initial
    if sceneActive { load(.refresh, reason: reason) } else { pendingRefresh = reason }
  }
  public func automaticRefresh(_ enabled: Bool, renderingID: UUID) {
    guard renderingID == self.renderingID else { return }
    automaticRefreshEnabled = enabled
    if !enabled {
      if pendingRefresh == .automatic { pendingRefresh = nil }
      for (direction, job) in jobs where job.reason == .automatic {
        job.task.cancel()
        jobs[direction] = nil
      }
    }
  }
  /// A visible local-search fallback keeps normal scrolling/playback, but a return or queued
  /// initial load cannot silently expand its local range. Explicit refresh/load-more still works.
  func useLoadedContentOnly(_ enabled: Bool) {
    let wasLimited = loadedContentOnly
    loadedContentOnly = enabled
    if wasLimited, !enabled { refreshIfOlder(than: refreshGate) }
  }

  /// Returning to the foreground refreshes only data older than the gate. Leaving the scene in
  /// the background never starts a request by itself.
  public func sceneActivity(_ active: Bool, renderingID: UUID) {
    guard renderingID == self.renderingID else { return }
    if sceneActive, !active { saveViewport() }
    let resumed = active && !sceneActive
    sceneActive = active
    guard resumed, phase == .ready, binding != nil, !automaticRefreshBlocked else { return }
    if let reason = pendingRefresh {
      pendingRefresh = nil
      load(.refresh, reason: reason)
    } else if automaticRefreshEnabled, refreshGate.isStale(fetchedAt: state?.fetchedAt, now: now())
    {
      load(.refresh, reason: .automatic)
    } else {
      retryAwaitingPath()
    }
  }

  /// A newer usable path lets each read that found none try once more; in the background it
  /// waits for the scene to become active.
  public func networkPath(_ path: NetworkPathState, renderingID: UUID) {
    guard renderingID == self.renderingID, path != self.path else { return }
    self.path = path
    retryAwaitingPath()
  }
  var awaitingPathDirections: Set<LoadDirection> { Set(awaitingPath.keys) }
  func retryAwaitingPath() {
    guard sceneActive, phase == .ready, binding != nil, path.isSatisfied,
      !automaticRefreshBlocked
    else { return }
    let ready = awaitingPath.filter {
      path.generation > $0.value.generation
        && ($0.value.reason != .automatic || automaticRefreshEnabled)
    }
    guard !ready.isEmpty else { return }
    // A refresh replaces every other direction's context, so it goes alone.
    if let refresh = ready[.refresh] {
      load(.refresh, reason: refresh.reason)
      return
    }
    for (direction, intent) in ready { load(direction, reason: intent.reason) }
  }
  func failedWithoutPath(
    _ direction: LoadDirection, since generation: UInt64, reason: ReadReason, token: UUID
  ) {
    guard token == renderingID else { return }
    awaitingPath[direction] = (generation, reason)
    // The path may already have changed while this read was in flight.
    retryAwaitingPath()
  }
  var loadingDirections: Set<LoadDirection> { Set(jobs.keys) }
  func failedOpening(_ token: UUID) {
    guard token == renderingID else { return }
    phase = .failed
    startup = nil
  }
  func beginProjection(_ snapshot: TimelineSnapshot) -> (UInt64, FilterRuleSet, UInt64)? {
    guard snapshot.binding == binding else { return nil }
    lastSnapshot = snapshot
    projectionSequence += 1
    return (projectionSequence, filters, filterRevision)
  }
  /// Projects the latest snapshot again under changed rules; the page keeps its data.
}

/// Feedback trees of the installed timeline state by entry, as `feedbackContext` used to find
/// them by scanning: the first entry with an ID, and the first module item with a child ID.
nonisolated struct TimelineFeedbackIndex: Sendable, Equatable {
  struct Entry: Sendable, Equatable {
    let tree: TimelineFeedback?
    /// Set for a module: its items' trees by child ID.
    let children: [String: TimelineFeedback?]?
  }
  private(set) var generation: UInt64?
  private var entries: [EntryIdentity: Entry] = [:]

  init() {}
  init(_ state: TimelineState) {
    generation = state.generation
    entries.reserveCapacity(state.entries.count)
    for entry in state.entries where entries[entry.id] == nil {
      var children: [String: TimelineFeedback?]?
      if case .module(let items) = entry.content {
        var trees: [String: TimelineFeedback?] = [:]
        for item in items where trees[item.id] == nil { trees[item.id] = .some(item.feedback) }
        children = trees
      }
      entries[entry.id] = Entry(tree: entry.feedback, children: children)
    }
  }

  func tree(entry: EntryIdentity, child: String?) -> TimelineFeedback? {
    guard let value = entries[entry] else { return nil }
    if let child, let children = value.children { return children[child] ?? nil }
    return value.tree
  }
}
