public import Foundation
import Observation
import RoostApplication
import RoostDiagnostics
public import RoostDomain
public import RoostIdentity

extension TimelinePageModel {
  public func applyFilters(_ next: TimelineFilters) { _ = reproject(next) }
  @discardableResult func reproject(_ next: TimelineFilters) -> Task<Void, Never>? {
    guard next.settled, next.account == nil || next.account == owner?.id,
      next.revision != filterRevision
    else { return nil }
    filters = next.rules
    feedKeywords = next.feedKeywords
    replyKeywords = next.replyKeywords
    hardLabor = next.hardLabor
    filterRevision = next.revision
    guard let snapshot = lastSnapshot,
      let (sequence, rules, revision) = beginProjection(snapshot)
    else { return nil }
    let token = renderingID
    let projector = self.projector
    return Task { @MainActor [weak self, projector] in
      guard let rows = try? await projector.project(snapshot, filters: rules) else { return }
      try? await self?.prepareAndAccept(
        snapshot, rows: rows, token: token, sequence: sequence, filterRevision: revision)
    }
  }
  /// A preparation may be rebased if another presentation or dismissal wins during the await.
  /// The raw projection still belongs to its original binding, sequence and filter revision.
  func prepareAndAccept(
    _ snapshot: TimelineSnapshot, rows: [TimelineEntryRow], token: UUID, sequence: UInt64,
    filterRevision: UInt64, local: Bool = false
  ) async throws {
    var allowIncremental = !local
    while true {
      try Task.checkCancellation()
      guard token == renderingID, snapshot.binding == binding else { return }
      if local {
        guard sequence == acceptedSequence, filterRevision == acceptedFilterRevision else { return }
      } else {
        guard sequence > acceptedSequence, filterRevision == self.filterRevision else { return }
        if acceptReusablePresentationIfPossible(
          snapshot, token: token, sequence: sequence, filterRevision: filterRevision)
        {
          return
        }
      }
      let baseline = presentationRevision
      let settings = presentationInputRevision
      if allowIncremental,
        let delta = homePostInteractionDeltaIfEligible(
          snapshot: snapshot, filterRevision: filterRevision)
      {
        guard
          let update = try await prepareHomePostInteraction(
            snapshot: snapshot, rawRows: rows)
        else {
          allowIncremental = false
          continue
        }
        try Task.checkCancellation()
        guard token == renderingID, snapshot.binding == binding else { return }
        guard sequence > acceptedSequence, filterRevision == self.filterRevision else { return }
        guard baseline == presentationRevision,
          settings == presentationInputRevision,
          installedPresentationInputRevision == settings,
          installedRulesRevision == filters.revision,
          filterRevision == acceptedFilterRevision,
          projectedSnapshot?.contentRevision == delta.previousContentRevision
        else {
          allowIncremental = false
          continue
        }
        rawRows = rows
        projectedSnapshot = snapshot
        acceptedSequence = sequence
        acceptedFilterRevision = filterRevision
        installedRulesRevision = filters.revision
        installHomePostInteraction(update, snapshot: snapshot)
        installedPresentationInputRevision = settings
        presentationRevision = UUID()
        return
      }
      let input = TimelinePresentationInput(
        snapshot: snapshot, rawRows: rows, previousRows: self.rows,
        previousLocalRows: localSearchRows, previousState: state, newPostEntries: newPostEntries,
        noticeDismissed: sequence <= noticeDismissedThroughSequence,
        options: projectionOptions, searchText: localSearchText,
        feedKeywords: feedKeywords, replyKeywords: replyKeywords, hardLabor: hardLabor,
        previousRowVersions: rowVersions, previousLocalRowVersions: localRowVersions,
        previousLoadedPostCount: loadedLocalPostCount,
        includeExposure: exposure != nil,
        includeExposureStatuses: !local,
        stateKnownUnchanged: local && displayedState != nil)
      let presentation = try await preparePresentation(input)
      try Task.checkCancellation()
      guard token == renderingID, snapshot.binding == binding else { return }
      if local {
        guard sequence == acceptedSequence, filterRevision == acceptedFilterRevision else { return }
      } else {
        guard sequence > acceptedSequence, filterRevision == self.filterRevision else { return }
      }
      guard baseline == presentationRevision, settings == presentationInputRevision else {
        allowIncremental = false
        continue
      }
      if !local {
        rawRows = rows
        projectedSnapshot = snapshot
        acceptedSequence = sequence
        acceptedFilterRevision = filterRevision
        installedRulesRevision = filters.revision
      }
      install(presentation, snapshot: snapshot)
      installedPresentationInputRevision = settings
      presentationRevision = UUID()
      return
    }
  }
  private func homePostInteractionDeltaIfEligible(
    snapshot: TimelineSnapshot, filterRevision: UInt64
  ) -> TimelinePostInteractionDelta? {
    guard snapshot.binding == binding,
      snapshot.binding.query.timeline == .home,
      projector is TimelineProjector,
      filterRevision == self.filterRevision,
      filterRevision == acceptedFilterRevision,
      installedRulesRevision == filters.revision,
      installedPresentationInputRevision == presentationInputRevision,
      focalEntry == nil,
      !hasFilteredReplies,
      displayedLocalRows.isEmpty,
      localRowVersions.isEmpty,
      displayedRows.count == rowIndices.count,
      displayedRows.count == rowIDs.count,
      displayedRows.count == orderedRowIDs.count,
      displayedRows.count == rowVersions.count,
      let previous = projectedSnapshot,
      displayedState != nil,
      let delta = TimelinePresentation.homePostInteractionDelta(from: previous, to: snapshot)
    else { return nil }
    return delta
  }
  private func prepareHomePostInteraction(
    snapshot: TimelineSnapshot, rawRows: [TimelineEntryRow]
  ) async throws -> TimelineHomePostInteractionUpdate? {
    guard let previousState = displayedState else { return nil }
    let input = TimelineHomePostInteractionInput(
      snapshot: snapshot,
      previousState: previousState,
      previousRawRows: self.rawRows,
      rawRows: rawRows,
      previousRows: displayedRows,
      rowIndices: rowIndices,
      rowIDs: rowIDs,
      anchorAliases: anchorAliases,
      keyboardTargets: keyboardTargets,
      options: projectionOptions,
      feedKeywords: feedKeywords,
      replyKeywords: replyKeywords,
      hardLabor: hardLabor)
    return try await TimelinePresentation.prepareHomePostInteraction(input)
  }
  private func installHomePostInteraction(
    _ update: TimelineHomePostInteractionUpdate, snapshot: TimelineSnapshot
  ) {
    if !update.updates.isEmpty {
      withMutation(keyPath: \.rows) {
        for item in update.updates {
          displayedRows[item.index] = item.row
          rowVersions[item.id] = item.version
          keyboardTargets.set(item.keyboardModuleTarget, at: item.index)
        }
        storedRowsRevision &+= 1
      }
    }
    if !displayedRows.isEmpty, input?.timeline == .home { LaunchMilestone.firstTimelineRows() }
    if update.stateChanged {
      withMutation(keyPath: \.state) { displayedState = snapshot.state }
      updateFeedbackIndexGeneration(snapshot.state, query: snapshot.binding.query)
    }
  }
  /// Reuses the installed presentation when a non-zero `contentRevision` snapshot for the same
  /// binding changes only loading, generation, or viewport state and no filter/local-projection
  /// change is pending.
  func acceptReusablePresentationIfPossible(
    _ snapshot: TimelineSnapshot, token: UUID, sequence: UInt64, filterRevision: UInt64
  ) -> Bool {
    guard token == renderingID,
      snapshot.binding == binding,
      projector is TimelineProjector,
      sequence > acceptedSequence,
      filterRevision == self.filterRevision,
      filterRevision == acceptedFilterRevision,
      installedRulesRevision == filters.revision,
      installedPresentationInputRevision == presentationInputRevision,
      let previous = projectedSnapshot,
      let previousState = displayedState,
      TimelinePresentation.canReuse(from: previous, to: snapshot)
    else { return false }
    projectedSnapshot = snapshot
    acceptedSequence = sequence
    acceptedFilterRevision = filterRevision
    if TimelinePresentation.reusableStateChanged(from: previousState, to: snapshot.state) {
      withMutation(keyPath: \.state) { displayedState = snapshot.state }
      updateFeedbackIndexGeneration(snapshot.state, query: snapshot.binding.query)
    }
    presentationRevision = UUID()
    return true
  }
  func install(_ presentation: TimelinePresentation, snapshot: TimelineSnapshot) {
    detailDeletedByYou =
      snapshot.binding.query.timeline == .post
      && snapshot.binding.query.owner.map {
        snapshot.deletedPosts.contains(PostIdentity(postID: $0))
      } == true
    rowVersions = presentation.rowVersions
    localRowVersions = presentation.localRowVersions
    if let previous = focalEntry, let next = presentation.focalEntry, previous != next {
      // The retained view may not emit new visibility or geometry when only its wire ID changed.
      if visible.remove(previous) != nil { visible.insert(next) }
      if let y = frames[previous] { frames[next] = y }
      if let y = contentPositions[previous] { contentPositions[next] = y }
    }
    focalEntry = presentation.focalEntry
    hasFilteredReplies = presentation.hasFilteredReplies
    if presentation.rowsChanged {
      withMutation(keyPath: \.rows) {
        displayedRows = presentation.rows
        displayedFacts = presentation.facts
        rowIndices = presentation.indices
        keyboardTargets = presentation.keyboardTargets
        storedRowsRevision &+= 1
      }
      containsOwnerHeader = presentation.ownerHeader
      containsAvailableProfileOwner = presentation.availableProfileOwner
      containsPost = presentation.containsPost
      rowIDs = presentation.ids
      orderedRowIDs = presentation.orderedIDs
      // This visits only the on-screen identities, never the full page or all entity bodies.
      firstVisible = visible.min {
        (rowIndices[$0] ?? Int.max) < (rowIndices[$1] ?? Int.max)
      }
      if let firstVisible, rowIndices[firstVisible] == nil { self.firstVisible = nil }
      // Only removed identities invalidate geometry; retained rows may have newer frame callbacks.
      for id in presentation.removedIDs {
        frames.removeValue(forKey: id)
        contentPositions.removeValue(forKey: id)
      }
    }
    if presentation.localRowsChanged {
      withMutation(keyPath: \.localSearchRows) {
        displayedLocalRows = presentation.localSearchRows
        // A refresh can move a window gap without changing any matching result.
        if !presentation.rowsChanged { displayedFacts = presentation.facts }
        storedLocalRowsRevision &+= 1
      }
    }
    loadedLocalPostCount = presentation.loadedPostCount
    matchingLocalPostCount = presentation.matchingPostCount
    anchorAliases = presentation.aliases
    newPostEntries = presentation.newPostEntries
    updateNewPostNotice()
    if presentation.hasExposureUpdate {
      exposure?.update(presentation.exposure)
    }
    if !presentation.rows.isEmpty, input?.timeline == .home { LaunchMilestone.firstTimelineRows() }
    if presentation.stateChanged {
      withMutation(keyPath: \.state) { displayedState = snapshot.state }
      updateFeedbackIndex(snapshot.state, query: snapshot.binding.query)
    }
    focus.reconcile(with: orderedRowIDs, indices: rowIndices)
  }
  @discardableResult
  public func applyReadingProjection(_ options: ReadingProjectionOptions) -> Task<Void, Never>? {
    guard options != projectionOptions else { return nil }
    projectionOptions = options
    presentationInputRevision = UUID()
    return prepareLocalPresentation()
  }
  /// Typing changes only the local projection. It neither opens a query nor fetches a page.
  @discardableResult
  public func searchLoadedPosts(_ text: String) -> Task<Void, Never>? {
    guard let input, [TimelineKind.bookmarks, .community].contains(input.timeline),
      localSearchText != text
    else { return nil }
    localSearchText = text
    if !isSearchingLoadedPosts { localSearchRowState.clear() }
    presentationInputRevision = UUID()
    return prepareLocalPresentation()
  }
  func prepareLocalPresentation() -> Task<Void, Never>? {
    localPresentation?.cancel()
    guard let snapshot = projectedSnapshot, let revision = acceptedFilterRevision else {
      return nil
    }
    let rows = rawRows
    let token = renderingID
    let sequence = acceptedSequence
    let task = Task<Void, Never> { @MainActor [weak self] in
      try? await self?.prepareAndAccept(
        snapshot, rows: rows, token: token, sequence: sequence, filterRevision: revision,
        local: true)
    }
    localPresentation = task
    return task
  }
  public func projectedAnchor(_ anchor: ViewportAnchor) -> ViewportAnchor? {
    let id = anchorAliases[anchor.entryID] ?? anchor.entryID
    if rowIDs[id] != nil {
      return ViewportAnchor(entryID: id, offset: anchor.offset)
    }
    return rows.first.map { ViewportAnchor(entryID: $0.id.entryID, offset: 0) }
  }
  func rowVersion(_ id: EntryIdentity, original: Bool = false) -> UUID? {
    if original { access(keyPath: \.localSearchRows) } else { access(keyPath: \.rows) }
    return original ? localRowVersions[id] : rowVersions[id]
  }
  func renderingIdentity(for entry: EntryIdentity) -> TimelineRowRenderingIdentity {
    guard entry == focalEntry, let owner else { return .entry(entry) }
    return .focal(entry.query, owner)
  }
  func entryIdentity(for identity: TimelineRowRenderingIdentity) -> EntryIdentity? {
    switch identity {
    case .entry(let entry): return entry
    case .focal(let query, let account):
      return owns(query: query, account: account) ? focalEntry : nil
    }
  }
  public var currentViewport: ViewportAnchor? {
    if isViewportRetained { return coveredViewport }
    if let pendingViewportCorrection { return pendingViewportCorrection }
    if let provided = viewportProvider?.currentViewportAnchor(for: renderingID) { return provided }
    if let settled = settledViewport, let normalizedScrollOffset {
      return ViewportAnchor(
        entryID: settled.anchor.entryID,
        offset: settled.anchor.offset + normalizedScrollOffset - settled.scrollOffset)
    }
    if let id = firstVisible, let contentY = contentPositions[id],
      let normalizedScrollOffset
    {
      return ViewportAnchor(entryID: id.entryID, offset: normalizedScrollOffset - contentY)
    }
    guard let id = firstVisible, let y = frames[id] else {
      return state?.viewport
    }
    return ViewportAnchor(entryID: id.entryID, offset: -y)
  }
  func setPendingViewportCorrection(_ anchor: ViewportAnchor?, renderingID: UUID) {
    guard renderingID == self.renderingID else { return }
    pendingViewportCorrection = anchor
  }
  /// After a programmatic move SwiftUI does not always report the rows now on screen, and the
  /// rows seen before the move stay "visible". Saving the reading position from them put a
  /// restored Home timeline back at its top on the next visit. The row the move put in place
  /// is the position until the scroll view reports a different set of visible rows.
  func settleViewport(_ anchor: ViewportAnchor, scrollOffset: Double, renderingID: UUID) {
    guard renderingID == self.renderingID, !isViewportRetained, scrollOffset.isFinite,
      anchor.offset.isFinite
    else { return }
    settledViewport = (anchor, scrollOffset)
  }
  /// A full-screen viewer may rotate the covered feed. Those layout changes must not
  /// replace the person's reading position or consume new entries as if they were read.
  func retainViewport(renderingID: UUID) {
    guard renderingID == self.renderingID, !isViewportRetained else { return }
    coveredViewport = currentViewport
    isViewportRetained = true
    recordScrollEvent([
      "event": "retain", "anchorOffset": String(describing: coveredViewport?.offset),
      "scrollOffset": String(describing: normalizedScrollOffset),
    ])
    saveViewport()
  }
  func releaseViewport(renderingID: UUID) -> ViewportAnchor? {
    guard renderingID == self.renderingID, isViewportRetained else { return nil }
    let anchor = coveredViewport.flatMap { projectedAnchor($0) }
    coveredViewport = nil
    isViewportRetained = false
    recordScrollEvent([
      "event": "release", "anchorOffset": String(describing: anchor?.offset),
      "scrollOffset": String(describing: normalizedScrollOffset),
      "rowVisible": String(anchor.map { isVisible($0.entryID) } ?? false),
    ])
    return anchor
  }
  /// Moves the keyboard reading position and returns the entry to bring on screen.
  @discardableResult
  public func moveFocus(by step: Int) -> EntryIdentity? {
    focus.move(by: step, in: orderedRowIDs, indices: rowIndices)
    return focus.entry
  }
  func keyboardRoute(for id: EntryIdentity) -> AppRoute? {
    guard let index = rowIndices[id] else { return nil }
    return keyboardTargets.route(in: displayedRows, at: index)
  }
  func keyboardPost(for id: EntryIdentity) -> PostRowModel? {
    guard let index = rowIndices[id] else { return nil }
    return keyboardTargets.post(in: displayedRows, at: index)
  }
  public var focusedRoute: AppRoute? {
    access(keyPath: \.rows)
    return focus.entry.flatMap { keyboardRoute(for: $0) }
  }
  public var focusedPost: PostRowModel? {
    access(keyPath: \.rows)
    return focus.entry.flatMap { keyboardPost(for: $0) }
  }
  public func focusedPost(matchingFilterRevision revision: UInt64) -> PostRowModel? {
    acceptedFilterRevision == revision ? focusedPost : nil
  }
  public func load(
    _ direction: LoadDirection, reason: ReadReason = .explicit, showLatest: Bool = false,
    windowLater: Bool? = nil
  ) {
    guard !cooldown.waiting,
      !loadedContentOnly || reason == .explicit,
      reason != .automatic || (automaticRefreshEnabled && !automaticRefreshBlocked)
    else { return }
    guard let reader, let binding, jobs[direction] == nil else { return }
    if direction != .refresh {
      guard jobs[.refresh] == nil else { return }
      if case .loading = state?.loads[.refresh] { return }
    }
    if direction == .refresh {
      for job in jobs.values { job.task.cancel() }
      jobs.removeAll()
      awaitingPath.removeAll()
    } else {
      awaitingPath[direction] = nil
    }
    automaticRefreshBlocked = false
    let id = UUID()
    let token = renderingID
    let generation = path.generation
    let viewport = viewportUpdate()
    let readNotBefore: ContinuousClock.Instant? =
      reason == .confirmation ? (requiredReadAfter ?? .now) : requiredReadAfter
    let task = Task { @MainActor [weak self, reader] in
      var withoutPath = false
      do {
        if let viewport {
          try Task.checkCancellation()
          try await reader.viewport(
            viewport.anchor, binding: binding, observation: viewport.observation)
        }
        let saved: TimelineCacheSaveResult
        if let windowLater {
          saved = try await reader.loadWindow(binding, later: windowLater)
        } else {
          saved = try await reader.loadWithCacheResult(
            direction, binding: binding, showLatest: showLatest, notBefore: readNotBefore)
        }
        self?.recordCache(saved, token: token)
        if direction == .refresh { self?.refreshed(token, notBefore: readNotBefore) }
      } catch {
        // Direction-specific failure is emitted by the domain store.
        let failure = TimelineReader.failure(of: error)
        withoutPath = failure == .offline
        if self?.renderingID == token {
          self?.cooldown.record(error)
          // A verification or account stop must not restart when SwiftUI reactivates a
          // covered page. Transient failures (transport, decoding, rate limits) may read again
          // on the next automatic chance; offline reads keep their one-new-path recovery below.
          if Self.stopsAutomaticReads(failure) {
            self?.automaticRefreshBlocked = true
            self?.pendingRefresh = nil
            self?.awaitingPath.removeAll()
          }
        }
      }
      self?.finish(direction, id: id, token: token)
      if withoutPath {
        self?.failedWithoutPath(direction, since: generation, reason: reason, token: token)
      }
    }
    jobs[direction] = Job(id: id, task: task, reason: reason, readNotBefore: readNotBefore)
  }
  /// A refresh is queued or under way. An empty page shows loading rather than its empty
  /// state until it ends, such as right after sign-in before the scene becomes active.
  public var awaitingRefresh: Bool { jobs[.refresh] != nil || pendingRefresh != nil }
  public var hasActiveLoad: Bool {
    state?.loads.values.contains { if case .loading = $0 { true } else { false } } == true
  }
  public func loadWindow(later: Bool = false) {
    guard let checkpoint = later ? state?.laterWindow : state?.earlierWindow else {
      load(.refresh, showLatest: true)
      return
    }
    for job in jobs.values { job.task.cancel() }
    jobs.removeAll()
    awaitingPath.removeAll()
    load(checkpoint.direction, windowLater: later)
  }
  public func refresh(showLatest: Bool = false) async {
    load(.refresh, showLatest: showLatest)
    if let task = jobs[.refresh]?.task { await task.value }
  }
  /// Refreshes data older than `gate` while the scene is active, for a model whose own gate
  /// never refreshes it but whose data is now shown on another page.
  public func refreshIfOlder(than gate: TimelineRefreshGate) {
    guard sceneActive, phase == .ready, binding != nil, !automaticRefreshBlocked,
      gate.isStale(fetchedAt: state?.fetchedAt, now: now())
    else { return }
    load(.refresh, reason: .automatic)
  }
  /// Refreshes even while a refresh is under way, cancelling it: an answer to a request sent
  /// earlier can predate a change the caller made or asked about. While the page is still
  /// opening, the refresh runs as soon as its snapshot is restored, however fresh.
  /// A supplied barrier reuses only a confirmation begun after it, including completed reads.
  /// Without one, the caller requires a new read even if another request is already running.
  public func reload(notBefore: ContinuousClock.Instant? = nil) {
    if let notBefore {
      if let confirmedReadAfter, confirmedReadAfter >= notBefore { return }
      if let pending = jobs[.refresh]?.readNotBefore, pending >= notBefore { return }
    }
    let barrier = notBefore ?? .now
    requiredReadAfter = max(requiredReadAfter ?? barrier, barrier)
    // A retained source page waits until it is visible again to reread relationship changes.
    guard sceneActive else {
      pendingRefresh = .confirmation
      return
    }
    guard binding != nil, phase == .ready else {
      if phase == .opening { reloadWhenOpen = true }
      return
    }
    jobs.removeValue(forKey: .refresh)?.task.cancel()
    load(.refresh, reason: .confirmation)
  }
  public func postVisibility(
    _ visible: Bool, slot: UUID, occurrence: OccurrenceIdentity, renderingID: UUID
  ) {
    if renderingID == self.renderingID {
      exposure?.visibility(visible, slot: slot, occurrence: occurrence)
    }
  }
  public func endPost(slot: UUID, occurrence: OccurrenceIdentity, renderingID: UUID) {
    if renderingID == self.renderingID { exposure?.end(slot: slot, occurrence: occurrence) }
  }
  public func exposureActive(_ active: Bool, renderingID: UUID) {
    if renderingID == self.renderingID { exposure?.setActive(active) }
  }
  public func recordFrame(
    _ id: EntryIdentity, y: Double, renderingID: UUID, contentY: Double? = nil
  ) {
    guard renderingID == self.renderingID, binding != nil, id.query == input,
      rowIndices[id] != nil
    else { return }
    frames[id] = y
    if let contentY, contentY.isFinite { contentPositions[id] = contentY }
  }
  /// Content coordinates change with layout, not with scrolling. The scroll view supplies
  /// one current offset for all rows, so rows never report their moving visible frames.
  public func recordContentPosition(_ id: EntryIdentity, y: Double, renderingID: UUID) {
    guard renderingID == self.renderingID, binding != nil, id.query == input,
      rowIndices[id] != nil, y.isFinite
    else { return }
    contentPositions[id] = y
  }
  public func visibleEntries(_ ids: [EntryIdentity], renderingID: UUID) {
    guard renderingID == self.renderingID, binding != nil, !isViewportRetained else { return }
    let next = Set(ids)
    guard next != visible else { return }
    visible = next
    settledViewport = nil
    firstVisible = next.filter { rowIndices[$0] != nil }.min { rowIndices[$0]! < rowIndices[$1]! }
    if updateNewPostNotice() { presentationRevision = UUID() }
  }
  /// Reaching a new row consumes that row and any older new rows. Moving down again does not
  /// make them unread. Only pending appearances above the current first visible row count.
  @discardableResult func updateNewPostNotice() -> Bool {
    let previous = newPostEntries
    if let firstVisible, let boundary = rowIndices[firstVisible] {
      newPostEntries = newPostEntries.filter { (rowIndices[$0] ?? Int.max) < boundary }
    }
    newPostCount = newPostEntries.count
    hasNewPosts = newPostCount > 0
    return previous != newPostEntries
  }
  /// Whether the entry is on screen now, as the scroll view last reported.
  public func isVisible(_ entryID: String) -> Bool { visible.contains { $0.entryID == entryID } }
  /// A visible row already at its requested identity may not emit another geometry change.
  func visibleContentPosition(_ entryID: String) -> Double? {
    guard let id = rowIDs[entryID], visible.contains(id) else { return nil }
    return contentPositions[id]
  }
  public func recordScrollOffset(
    _ offset: Double, renderingID: UUID, normalizedOffset: Double? = nil
  ) {
    guard renderingID == self.renderingID, offset.isFinite, !isViewportRetained else { return }
    scrollOffset = offset
    if let normalizedOffset, normalizedOffset.isFinite {
      normalizedScrollOffset = normalizedOffset
    }
  }
  func viewportUpdate() -> ViewportUpdate? {
    guard !isSearchingLoadedPosts, binding != nil, viewportObservation < UInt64.max else {
      return nil
    }
    viewportObservation += 1
    return ViewportUpdate(anchor: currentViewport, observation: viewportObservation)
  }
  /// The actual ownership sequence counts boundary submissions, independent of frame callbacks.
  var viewportSubmissionCount: UInt64 { viewportObservation }
  @discardableResult
  public func saveViewport() -> Task<Void, Never>? {
    guard let reader, let binding, let update = viewportUpdate() else { return nil }
    pendingViewportSave = ViewportSave(reader: reader, binding: binding, update: update)
    if let viewportSaveTask { return viewportSaveTask }
    let id = UUID()
    viewportSaveID = id
    let task = Task<Void, Never> { @MainActor [weak self] in
      while let next = self?.takeViewportSave(id) {
        do {
          try Task.checkCancellation()
          try await next.reader.viewport(
            next.update.anchor, binding: next.binding, observation: next.update.observation)
          try await next.reader.saveViewport(binding: next.binding)
        } catch {
          // An old binding or a failed disposable cache write cannot affect a replacement page.
        }
      }
      if self?.viewportSaveID == id {
        self?.viewportSaveTask = nil
        self?.viewportSaveID = nil
      }
    }
    viewportSaveTask = task
    return task
  }
  func takeViewportSave(_ id: UUID) -> ViewportSave? {
    guard viewportSaveID == id else { return nil }
    let next = pendingViewportSave
    pendingViewportSave = nil
    return next
  }
  /// Returns whether this scroll event started an append. Failed appends stay manual.
  /// Scrolling to the end pages on even after a failed refresh: only the append's own failure
  /// stops it.
  @discardableResult public func loadOlderIfAvailable() -> Bool {
    guard !isSearchingLoadedPosts, sceneActive,
      TimelineContinuation.hasMore(in: state),
      jobs.isEmpty, !hasActiveLoad,
      state?.loads[.append] == nil || state?.loads[.append] == .idle
    else { return false }
    load(.append)
    return jobs[.append] != nil
  }
  /// Failures that need the person (verification, account access) or will not change by
  /// reading again.
  static func stopsAutomaticReads(_ failure: TimelineFailure) -> Bool {
    [.verification, .accountAccess, .unavailable].contains(failure)
  }
  func finish(_ direction: LoadDirection, id: UUID, token: UUID) {
    guard token == renderingID, jobs[direction]?.id == id else { return }
    jobs.removeValue(forKey: direction)
  }
  func recordCache(_ result: TimelineCacheSaveResult, token: UUID) {
    if token == renderingID { cacheSaveResult = result }
  }
  /// A committed refresh replaces what was restored, so the page no longer shows saved content.
  func refreshed(_ token: UUID, notBefore: ContinuousClock.Instant?) {
    guard token == renderingID else { return }
    cacheState = .fresh
    if let notBefore { confirmedReadAfter = max(confirmedReadAfter ?? notBefore, notBefore) }
  }
}
