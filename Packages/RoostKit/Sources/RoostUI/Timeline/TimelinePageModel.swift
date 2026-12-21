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

/// Supplies the current live viewport anchor directly from a UIKit collection controller without
/// retaining the controller from `TimelinePageModel`.
@MainActor protocol TimelineViewportProviding: AnyObject {
  func currentViewportAnchor(for renderingID: UUID) -> ViewportAnchor?
}

/// Main-actor presentation controller for one timeline page. Separates background projection from
/// view installation so stale projections cannot overwrite a newer query, distinguishes cache
/// replay from prepend/append insertions so refreshes never blindly jump to the top, retains
/// existing rows on directional load failure with targeted retry state, and gates foreground
/// refreshes by snapshot age rather than background polling.
@MainActor @Observable
public final class TimelinePageModel {
  var feedUpdates = HomeFeedUpdates()
  @ObservationIgnored var lastAutomaticAttempt: Date?
  @ObservationIgnored var gapPrefetch: Task<Void, Never>?
  @ObservationIgnored var prefetchedGaps: [String: TimelineCursor] = [:]
  @ObservationIgnored var newPostEntries: Set<EntryIdentity> = []
  /// Newly published post IDs suppressed from the "new posts" pill on the author's own profile.
  @ObservationIgnored var suppressedNewPosts: Set<PostIdentity> = []
  public internal(set) var hasNewPosts = false
  public internal(set) var newPostCount = 0
  /// A deliberate jump acknowledges this notice, without marking posts as read.
  func consumeNewPosts(renderingID: UUID) -> Bool {
    guard renderingID == self.renderingID, binding != nil, hasNewPosts else { return false }
    clearNewPostNotice()
    return true
  }
  public func clearNewPostNotice() {
    if feedUpdates.buffered && !feedUpdates.pending.isEmpty {
      revealUpdates(feedUpdates.pending)
    }
    newPostEntries = []
    suppressedNewPosts.removeAll()
    if hasNewPosts { hasNewPosts = false }
    if newPostCount != 0 { newPostCount = 0 }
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
  /// Reuses the installed feedback trees on loads-only state transitions, updating only the
  /// generation without rebuilding or deep-comparing page-sized dictionaries on the main actor.
  func updateFeedbackIndexGeneration(_ state: TimelineState, query: QueryIdentity) {
    guard query.timeline == .home, query.sort == "ranked" else {
      if storedFeedbackIndex.generation != nil {
        withMutation(keyPath: \.feedbackIndex) { storedFeedbackIndex = TimelineFeedbackIndex() }
      }
      return
    }
    guard storedFeedbackIndex.generation != state.generation else { return }
    if storedFeedbackIndex.generation != nil {
      withMutation(keyPath: \.feedbackIndex) {
        storedFeedbackIndex.updateGeneration(state.generation)
      }
    } else {
      updateFeedbackIndex(state, query: query)
    }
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
  @ObservationIgnored var storedRowsRevision: UInt64 = 0 {
    didSet { clearRowMemos() }
  }
  public var rowsRevision: UInt64 {
    access(keyPath: \.rows)
    return storedRowsRevision
  }
  @ObservationIgnored var storedLocalRowsRevision: UInt64 = 0 {
    didSet { clearRowMemos() }
  }
  private func clearRowMemos() {
    notificationSourcesMemo = nil
  }
  var hasNotificationSourcesMemo: Bool { notificationSourcesMemo != nil }
  /// Observe the same rows that the page uses, including behind an active local search.
  @ObservationIgnored var displayedFacts = TimelinePageFacts()
  var facts: TimelinePageFacts {
    if let input, LoadedPostSearch.showsOriginalRows(for: input) {
      access(keyPath: \.localSearchRows)
    } else {
      access(keyPath: \.rows)
    }
    return displayedFacts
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
  public internal(set) var localSearchMedia = LoadedPostMedia.all
  /// The criteria of the installed `rows`, so an appended page is the only part filtered next.
  @ObservationIgnored var installedSearch: LoadedPostSearch.Criteria?
  /// Older pages read while a bookmarks or liked-posts filter finds nothing new.
  let filterScan = LoadedPostFilterScan()
  /// The last older-page read that failed, by job, for the filter's round to report.
  @ObservationIgnored var appendFailure: (job: UUID, failure: TimelineFailure)?
  /// Set when an append commits before its projected snapshot installs on the main actor, so
  /// automatic scroll pagination waits for the updated `noContentPages` count instead of firing
  /// again against the pre-commit state.
  @ObservationIgnored var awaitingCommittedAppendState:
    (revision: UInt64, lastRead: ContinuousClock.Instant?)?
  /// The unfiltered projection remains mounted while local search uses a separate result list.
  @ObservationIgnored var displayedLocalRows: [TimelineEntryRow] = []
  public var localSearchRows: [TimelineEntryRow] {
    access(keyPath: \.localSearchRows)
    return displayedLocalRows
  }
  public internal(set) var loadedLocalPostCount = 0
  public internal(set) var matchingLocalPostCount = 0
  public var isSearchingLoadedPosts: Bool {
    LoadedPostFilter(text: localSearchText, media: localSearchMedia).isActive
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
  @ObservationIgnored let rowState = TimelineRowStateStore()
  @ObservationIgnored let localSearchRowState = TimelineRowStateStore()
  @ObservationIgnored private let projectionPurpose: TimelineProjectionPurpose
  @ObservationIgnored private let injectedProjector: (any TimelineProjecting)?
  @ObservationIgnored private(set) var ownedProjector: TimelineProjector?
  var snapshotScope: TimelineSnapshotScope {
    guard injectedProjector == nil else { return .full }
    switch projectionPurpose {
    case .full: return .full
    case .ownProfileHeader: return .ownProfileHeader
    case .stateOnly: return .stateOnly
    }
  }
  var projector: any TimelineProjecting {
    if let injectedProjector { return injectedProjector }
    if let ownedProjector { return ownedProjector }
    let created = TimelineProjector(purpose: projectionPurpose)
    ownedProjector = created
    return created
  }
  @ObservationIgnored let preparePresentation:
    @Sendable (TimelinePresentationInput) async throws -> TimelinePresentation
  @ObservationIgnored var localPresentation: Task<Void, Never>?
  @ObservationIgnored var presentationRevision = UUID()
  @ObservationIgnored var presentationInputRevision = UUID()
  @ObservationIgnored var installedPresentationInputRevision: UUID?
  @ObservationIgnored var installedRulesRevision: UInt64?
  @ObservationIgnored var noticeDismissedThroughSequence: UInt64 = 0
  @ObservationIgnored var visible: Set<EntryIdentity> = []
  @ObservationIgnored var rowIndices: [EntryIdentity: Int] = [:]
  @ObservationIgnored var rowIDs: [String: EntryIdentity] = [:]
  @ObservationIgnored var orderedRowIDs: [EntryIdentity] = []
  @ObservationIgnored var focalEntry: EntryIdentity?
  @ObservationIgnored var keyboardTargets = TimelineKeyboardTargets()
  @ObservationIgnored var rowVersions: [EntryIdentity: UUID] = [:]
  @ObservationIgnored var localRowVersions: [EntryIdentity: UUID] = [:]
  @ObservationIgnored var firstVisible: EntryIdentity?
  @ObservationIgnored weak var viewportProvider: (any TimelineViewportProviding)?
  /// Last anchor handed off by the collection controller on detach or teardown, used only after
  /// `viewportProvider` is cleared so closing or saving still preserves the reader's position.
  @ObservationIgnored var recordedViewport: ViewportAnchor?
  @ObservationIgnored var viewportObservation: UInt64 = 0
  @ObservationIgnored var coveredViewport: ViewportAnchor?
  @ObservationIgnored var isViewportRetained = false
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
  /// The opening read of a page that `opensAtLatest` shows the latest rows from the top, as a
  /// refresh at the top does, until a refresh lands; the cached rows meanwhile open at the
  /// top too, not at the saved reading position.
  @ObservationIgnored var refreshShowsLatest = false
  /// Only a retry inherits the failed request's first-page intent.
  @ObservationIgnored var retryShowsLatest = false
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
  public convenience init(
    refreshGate: TimelineRefreshGate = TimelineRefreshGate(), now: @escaping () -> Date = Date.init
  ) {
    self.init(refreshGate: refreshGate, now: now, projectionPurpose: .full)
  }
  init(
    refreshGate: TimelineRefreshGate = TimelineRefreshGate(),
    now: @escaping () -> Date = Date.init,
    projectionPurpose: TimelineProjectionPurpose
  ) {
    self.refreshGate = refreshGate
    self.now = now
    self.projectionPurpose = projectionPurpose
    injectedProjector = nil
    preparePresentation = TimelinePresentation.prepare
  }
  init(
    projector: any TimelineProjecting,
    prepare: @escaping @Sendable (TimelinePresentationInput) async throws -> TimelinePresentation =
      TimelinePresentation.prepare
  ) {
    projectionPurpose = .full
    injectedProjector = projector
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
      TimelinePageStartup.launchClose(
        previous: nil, reader: reader, binding: binding, anchor: final?.anchor,
        observation: final?.observation)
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
    let preparePresentation = self.preparePresentation
    let pendingClose = pendingCloses[query]?.task
    let initial = TimelinePageStartup.InitialContext(
      filters: filters.rules,
      filterRevision: filters.revision,
      feedKeywords: filters.feedKeywords,
      replyKeywords: filters.replyKeywords,
      hardLabor: filters.hardLabor,
      options: projection,
      includeExposure: exposure != nil,
      presentationInputRevision: presentationInputRevision,
      presentationRevision: presentationRevision)
    // Each opening owns a fresh slot, so a delayed close cannot unbind a reopened page.
    let slot = UUID()
    startup = TimelinePageStartup.startOpening(
      slot: slot, query: query, account: account, reader: reader, pendingClose: pendingClose,
      token: token, refresh: refresh, initial: initial, snapshotScope: snapshotScope,
      projector: projector, preparePresentation: preparePresentation, model: self)
  }
  @discardableResult
  public func stop() -> Task<Void, Never>? {
    let finalViewport = viewportUpdate()
    feedUpdates = HomeFeedUpdates()
    lastAutomaticAttempt = nil
    gapPrefetch?.cancel()
    gapPrefetch = nil
    prefetchedGaps = [:]
    projectedSnapshot = nil
    localSearchText = ""
    localSearchMedia = .all
    installedSearch = nil
    filterScan.reset()
    appendFailure = nil
    awaitingCommittedAppendState = nil
    rowState.clear()
    localSearchRowState.clear()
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
    installedPresentationInputRevision = nil
    installedRulesRevision = nil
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
      let closeTask = TimelinePageStartup.launchClose(
        previous: previous, reader: reader, binding: binding, anchor: finalViewport?.anchor,
        observation: finalViewport?.observation)
      pendingCloses[query] = (closeID, closeTask)
      closing = Task { @MainActor [weak self] in
        await closeTask.value
        if self?.pendingCloses[query]?.id == closeID {
          self?.pendingCloses.removeValue(forKey: query)
        }
      }
    } else {
      closing = nil
    }
    binding = nil
    reader = nil
    ownedProjector = nil
    filters = .empty
    feedKeywords = .empty
    replyKeywords = .empty
    hardLabor = .empty
    filterRevision = 0
    projectionOptions = ReadingProjectionOptions()
    withMutation(keyPath: \.rows) {
      displayedRows = []
      displayedFacts = TimelinePageFacts()
      rowIndices.removeAll()
      keyboardTargets.removeAll()
      storedRowsRevision &+= 1
    }
    containsOwnerHeader = false
    containsAvailableProfileOwner = false
    containsPost = false
    detailDeletedByYou = false
    rawRows = []
    anchorAliases = [:]
    newPostEntries = []
    suppressedNewPosts.removeAll()
    if hasNewPosts { hasNewPosts = false }
    if newPostCount != 0 { newPostCount = 0 }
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
    refreshShowsLatest = false
    retryShowsLatest = false
    requiredReadAfter = nil
    confirmedReadAfter = nil
    cooldown.reset()
    awaitingPath.removeAll()
    focus = TimelineKeyboardFocus()
    acceptedFilterRevision = nil
    lastSnapshot = nil
    visible.removeAll()
    rowIDs.removeAll()
    orderedRowIDs.removeAll()
    focalEntry = nil
    hasFilteredReplies = false
    rowVersions.removeAll()
    localRowVersions.removeAll()
    firstVisible = nil
    recordedViewport = nil
    coveredViewport = nil
    isViewportRetained = false
    viewportObservation = 0
    return closing
  }
  func finishOpening(
    binding: TimelineBinding,
    cache: TimelineCacheState,
    snapshots: AsyncStream<TimelineSnapshot>,
    firstSnapshot: TimelineSnapshot?,
    prepared: TimelinePageStartup.PreparedSnapshot?,
    token: UUID,
    refresh: Bool
  ) -> Bool {
    guard token == renderingID, !Task.isCancelled else { return false }
    self.binding = binding
    startup = nil
    var replayFirst = false
    if let prepared,
      filterRevision == prepared.context.filterRevision,
      presentationInputRevision == prepared.context.presentationInputRevision,
      presentationRevision == prepared.context.presentationRevision,
      localSearchText.isEmpty, localSearchMedia == .all,
      noticeDismissedThroughSequence == 0,
      displayedRows.isEmpty,
      displayedState == nil
    {
      lastSnapshot = prepared.snapshot
      projectionSequence += 1
      rawRows = prepared.rawRows
      projectedSnapshot = prepared.snapshot
      acceptedSequence = projectionSequence
      acceptedFilterRevision = prepared.context.filterRevision
      installedRulesRevision = prepared.context.filters.revision
      install(prepared.presentation, snapshot: prepared.snapshot)
      installedPresentationInputRevision = prepared.context.presentationInputRevision
      presentationRevision = UUID()
    } else if let firstSnapshot {
      lastSnapshot = firstSnapshot
      replayFirst = true
    }
    observation = observeSnapshots(snapshots, replayFirst: replayFirst, token: token)
    didRestore(cache, token: token, refresh: refresh)
    return true
  }
  private func observeSnapshots(
    _ snapshots: AsyncStream<TimelineSnapshot>,
    replayFirst: Bool,
    token: UUID
  ) -> Task<Void, Never> {
    let projector = self.projector
    return Task { @MainActor [weak self, projector] in
      do {
        var iterator = snapshots.makeAsyncIterator()
        var pendingReplay = replayFirst
        while true {
          let snapshot: TimelineSnapshot
          if pendingReplay {
            pendingReplay = false
            guard let first = self?.lastSnapshot else { return }
            snapshot = first
          } else if let next = await iterator.next() {
            snapshot = next
          } else {
            return
          }
          try Task.checkCancellation()
          guard self?.renderingID == token,
            let (sequence, filters, filterRevision) = self?.beginProjection(snapshot)
          else { return }
          if self?.acceptReusablePresentationIfPossible(
            snapshot, token: token, sequence: sequence, filterRevision: filterRevision) == true
          {
            continue
          }
          let rows = try await projector.project(snapshot, filters: filters)
          try Task.checkCancellation()
          try await self?.prepareAndAccept(
            snapshot, rows: rows, token: token, sequence: sequence,
            filterRevision: filterRevision)
          guard self != nil else { return }
        }
      } catch {
        // The owner decides cancellation and page replacement.
      }
    }
  }
  /// X search results rank the moment: the read that opens a search lands at the top of what X
  /// returns now instead of holding the row an earlier visit left at the top. Held there, a
  /// new first result scrolls the list by its height and the navigation bar folds away the
  /// field that names the search.
  /// Following in its popular order likewise opens a read at the top of X's new ranking.
  nonisolated static func opensAtLatest(_ query: QueryIdentity) -> Bool {
    query.timeline == .search || query.isFollowingPopular
  }
  func didRestore(_ cache: TimelineCacheState, token: UUID, refresh: Bool) {
    guard token == renderingID else { return }
    cacheState = cache
    phase = .ready
    let opensAtLatest = binding.map { Self.opensAtLatest($0.query) } ?? false
    // A required reload can be queued either while visible or while covered. Returning
    // before restoration finishes must consume that intent even when the cache is fresh.
    if reloadWhenOpen || pendingRefresh != nil {
      refreshShowsLatest = opensAtLatest
      let reason = reloadWhenOpen ? ReadReason.confirmation : (pendingRefresh ?? .confirmation)
      reloadWhenOpen = false
      pendingRefresh = sceneActive ? nil : reason
      if sceneActive { load(.refresh, reason: reason) }
      return
    }
    guard refresh, cache != .fresh else { return }
    refreshShowsLatest = opensAtLatest
    let reason: ReadReason = cache == .stale ? .automatic : .initial
    if sceneActive { load(.refresh, reason: reason) } else { pendingRefresh = reason }
  }
  public func automaticRefresh(_ enabled: Bool, renderingID: UUID) {
    guard renderingID == self.renderingID else { return }
    automaticRefreshEnabled = enabled
    if !enabled {
      gapPrefetch?.cancel()
      if pendingRefresh == .automatic { pendingRefresh = nil }
      for (direction, job) in jobs where job.reason == .automatic {
        job.task.cancel()
        jobs[direction] = nil
        if case .middle(let id) = direction { prefetchedGaps[id] = nil }
      }
    } else {
      scheduleGapPrefetch()
    }
  }
  /// A visible local-search fallback keeps normal scrolling/playback, but a return or queued
  /// initial load cannot silently expand its local range. Explicit refresh/load-more still works.
  func useLoadedContentOnly(_ enabled: Bool) {
    let wasLimited = loadedContentOnly
    loadedContentOnly = enabled
    if wasLimited, !enabled { refreshIfOlder(than: refreshGate) }
  }

  /// Cache validity stays at five minutes. A mounted Home page can catch up sooner. Following
  /// in its popular order never refreshes by itself once open: a new ranking replaces the list,
  /// so only an explicit refresh (or reopening an expired cache) may move the reader.
  var needsForegroundRefresh: Bool {
    if input?.isFollowingPopular == true { return false }
    let gate =
      input?.timeline == .home
      ? TimelineRefreshGate(minimumAge: min(90, refreshGate.minimumAge)) : refreshGate
    return gate.isStale(fetchedAt: state?.fetchedAt, now: now())
  }

  /// Returning to the foreground refreshes only data older than the gate. Leaving the scene in
  /// the background never starts a request by itself.
  public func sceneActivity(_ active: Bool, renderingID: UUID) {
    guard renderingID == self.renderingID else { return }
    if sceneActive, !active {
      gapPrefetch?.cancel()
      saveViewport()
    }
    let resumed = active && !sceneActive
    sceneActive = active
    guard resumed, phase == .ready, binding != nil, !automaticRefreshBlocked else { return }
    defer { scheduleGapPrefetch() }
    if let reason = pendingRefresh {
      pendingRefresh = nil
      load(.refresh, reason: reason)
    } else if awaitingPath[.refresh]?.reason == .explicit {
      retryAwaitingPath()
    } else if automaticRefreshEnabled, needsForegroundRefresh {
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
    scheduleGapPrefetch()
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
      retryRefresh(reason: refresh.reason)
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
    reader = nil
    ownedProjector = nil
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

  mutating func updateGeneration(_ generation: UInt64) {
    self.generation = generation
  }

  func tree(entry: EntryIdentity, child: String?) -> TimelineFeedback? {
    guard let value = entries[entry] else { return nil }
    if let child, let children = value.children { return children[child] ?? nil }
    return value.tree
  }
}
