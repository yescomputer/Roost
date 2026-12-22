import Foundation
import RoostDomain
import RoostIdentity

/// Immutable inputs captured in one main-actor transaction. No UI object crosses this boundary.
nonisolated struct TimelinePresentationInput: Sendable {
  let snapshot: TimelineSnapshot
  let rawRows: [TimelineEntryRow]
  let previousRows: [TimelineEntryRow]
  let previousLocalRows: [TimelineEntryRow]
  let previousState: TimelineState?
  let newPostEntries: Set<EntryIdentity>
  let noticeDismissed: Bool
  let options: ReadingProjectionOptions
  let searchText: String
  var searchMedia: LoadedPostMedia = .all
  /// The criteria that produced `previousRows` from `previousLocalRows`, when they were filtered.
  var previousSearch: LoadedPostSearch.Criteria? = nil
  var feedKeywords: KeywordMatcher = .empty
  var replyKeywords: KeywordMatcher = .empty
  var hardLabor: HardLaborHandleMatcher = .empty
  var previousRowVersions: [EntryIdentity: UUID] = [:]
  var previousLocalRowVersions: [EntryIdentity: UUID] = [:]
  var previousLoadedPostCount: Int? = nil
  var includeExposure: Bool = true
  var includeExposureStatuses: Bool = true
  var stateKnownUnchanged: Bool = false
}

/// Immutable inputs for updating an installed `.home` presentation across a single-post
/// like/bookmark delta off the main actor.
nonisolated struct TimelineHomePostInteractionInput: Sendable {
  let snapshot: TimelineSnapshot
  let previousState: TimelineState
  let previousRawRows: [TimelineEntryRow]
  let rawRows: [TimelineEntryRow]
  let previousRows: [TimelineEntryRow]
  let rowIndices: [EntryIdentity: Int]
  let rowIDs: [String: EntryIdentity]
  let anchorAliases: [String: String]
  let keyboardTargets: TimelineKeyboardTargets
  let options: ReadingProjectionOptions
  let feedKeywords: KeywordMatcher
  let replyKeywords: KeywordMatcher
  let hardLabor: HardLaborHandleMatcher
}

/// Minimal patch returned by `TimelinePresentation.prepareHomePostInteraction(_:)` so the main
/// actor updates only changed visible rows, their versions, and any changed module keyboard
/// indices.
nonisolated struct TimelineHomePostInteractionUpdate: Sendable {
  nonisolated struct RowUpdate: Sendable {
    let index: Int
    let id: EntryIdentity
    let row: TimelineEntryRow
    let version: UUID
    let keyboardModuleTarget: TimelineKeyboardTargets.Module?
  }

  let updates: [RowUpdate]
  let stateChanged: Bool
}

/// All page-sized work finishes before the main actor installs a presentation.
nonisolated struct TimelinePresentation: Sendable {
  let rows: [TimelineEntryRow]
  let rowsChanged: Bool
  let localRowsChanged: Bool
  let stateChanged: Bool
  let localSearchRows: [TimelineEntryRow]
  /// The criteria `rows` were filtered by; nil when they show the whole list.
  let search: LoadedPostSearch.Criteria?
  let loadedPostCount: Int
  let matchingPostCount: Int
  let aliases: [String: String]
  let indices: [EntryIdentity: Int]
  let ids: [String: EntryIdentity]
  let orderedIDs: [EntryIdentity]
  let focalEntry: EntryIdentity?
  let hasFilteredReplies: Bool
  let removedIDs: [EntryIdentity]
  /// The rows include the page owner's header: the profile's account or the community's own
  /// header, after which the page's section controls go.
  let ownerHeader: Bool
  let availableProfileOwner: Bool
  let containsPost: Bool
  let newPostEntries: Set<EntryIdentity>
  let keyboardTargets: TimelineKeyboardTargets
  let exposure: TimelineExposureSnapshot
  let hasExposureUpdate: Bool
  let rowVersions: [EntryIdentity: UUID]
  let localRowVersions: [EntryIdentity: UUID]
  let facts: TimelinePageFacts

  func keyboardPost(for id: EntryIdentity) -> PostRowModel? {
    guard let index = indices[id] else { return nil }
    return keyboardTargets.post(in: rows, at: index)
  }

  func keyboardRoute(for id: EntryIdentity) -> AppRoute? {
    guard let index = indices[id] else { return nil }
    return keyboardTargets.route(in: rows, at: index)
  }

  @concurrent static func prepare(_ input: TimelinePresentationInput) async throws -> Self {
    try Task.checkCancellation()
    let query = input.snapshot.binding.query
    let keywords = try KeywordTimelineProjection(
      input.rawRows, snapshot: input.snapshot, feed: input.feedKeywords,
      replies: input.replyKeywords)
    let hardLabor = try HardLaborTimelineProjection(
      keywords.rows, query: query, matcher: input.hardLabor)
    let notifications =
      query.timeline == .notifications ? NotificationGrouping(hardLabor.rows) : nil
    let projection = ReadingProjection(
      notifications?.rows ?? hardLabor.rows, options: input.options)
    let localSearch = LoadedPostSearch.supports(query.timeline)
    let criteria =
      localSearch
      ? LoadedPostSearch.Criteria(
        text: input.searchText, media: input.searchMedia, timeline: query.timeline) : nil
    let search = criteria?.isActive == true ? criteria : nil
    let filteredBySearch = search != nil
    var rows =
      if let search {
        try LoadedPostSearch.filter(
          projection.rows, criteria: search,
          previous: input.previousSearch.map { (input.previousLocalRows, input.previousRows, $0) })
      } else {
        projection.rows
      }
    var focalEntry: EntryIdentity?
    if query.timeline == .post {
      for index in rows.indices {
        guard
          let child = rows[index].children.first(where: {
            if case .post(let post) = $0.content, let id = post.id {
              return id.postID == query.owner && post.owner == input.snapshot.binding.account
                && !post.isRepost
            }
            return false
          })
        else { continue }
        // Only one placement is focal; repeated posts keep their own entry identities.
        rows[index].focalChildID = child.id
        focalEntry = rows[index].id
        break
      }
    }
    if query.timeline == .lists {
      rows = TimelinePageFacts.ownListsFirst(rows, owner: input.snapshot.binding.account)
    }
    var indices: [EntryIdentity: Int] = [:]
    indices.reserveCapacity(rows.count)
    var ids: [String: EntryIdentity] = [:]
    ids.reserveCapacity(rows.count)
    var orderedIDs: [EntryIdentity] = []
    orderedIDs.reserveCapacity(rows.count)
    let state = input.snapshot.state
    let computeRefreshNotice =
      !input.stateKnownUnchanged && !input.noticeDismissed && query.timeline != .post
      && state.lastRefresh?.startedAt != input.previousState?.lastRefresh?.startedAt
      && state.lastRefresh?.showLatest != true
      && state.lastRead?.windowNavigation != true
    let needsVisiblePosts =
      computeRefreshNotice
      || (!input.newPostEntries.isEmpty
        && state.lastRefresh?.showLatest != true
        && state.lastRead?.windowNavigation != true)
    var visiblePosts: Set<EntryIdentity> = []
    if needsVisiblePosts { visiblePosts.reserveCapacity(rows.count) }
    var matchingPostIDs: Set<PostIdentity> = []
    matchingPostIDs.reserveCapacity(rows.count)
    var ownerHeader = false
    var availableOwner = false
    var containsPost = false
    var keyboardTargets = TimelineKeyboardTargets()
    for (index, row) in rows.enumerated() {
      try Task.checkCancellation()
      indices[row.id] = index
      ids[row.id.entryID] = row.id
      orderedIDs.append(row.id)
      let isModule = row.children.count > 1
      var modulePostIndex: Int?
      var moduleRouteIndex: Int?
      var childIndex = 0
      for child in row.children {
        if isModule {
          if modulePostIndex == nil, TimelineKeyboardFocus.post(in: child) != nil {
            modulePostIndex = childIndex
          }
          if moduleRouteIndex == nil, TimelineKeyboardFocus.destination(in: child) != nil {
            moduleRouteIndex = childIndex
          }
          childIndex += 1
        }
        switch child.content {
        case .post(let post):
          containsPost = true
          if post.available {
            if needsVisiblePosts { visiblePosts.insert(row.id) }
            if let id = post.id { matchingPostIDs.insert(id) }
          }
        case .user(let user):
          if query.timeline == .user && user.id.userID == query.owner
            || query.timeline == .userName
              && user.username?.lowercased() == query.owner?.lowercased()
          {
            ownerHeader = true
            availableOwner = availableOwner || user.available
          }
        case .community(let community):
          if query.timeline == .community && community.id == query.owner { ownerHeader = true }
        default: break
        }
      }
      if isModule {
        keyboardTargets.set(
          TimelineKeyboardTargets.Module(postIndex: modulePostIndex, routeIndex: moduleRouteIndex),
          at: index)
      }
    }
    var notice = input.newPostEntries
    if computeRefreshNotice {
      let previousPosts = Set(
        input.previousRows.compactMap { row -> EntryIdentity? in
          row.children.contains {
            if case .post(let post) = $0.content { return post.available }
            return false
          } ? row.id : nil
        })
      if !previousPosts.isEmpty {
        if let boundary = rows.firstIndex(where: { previousPosts.contains($0.id) }) {
          notice.formUnion(Set(rows[..<boundary].map(\.id)).intersection(visiblePosts))
        } else {
          // Replacing local placeholders with server entries proves no new prefix.
          notice = []
        }
      }
    }
    if state.lastRefresh?.showLatest == true || state.lastRead?.windowNavigation == true {
      notice = []
    }
    if !notice.isEmpty {
      notice.formIntersection(visiblePosts)
    }
    // One comparison per row gives both each row's version and whether the list changed.
    func versions(
      _ rows: [TimelineEntryRow], previous: [TimelineEntryRow], versions: [EntryIdentity: UUID]
    ) throws -> (versions: [EntryIdentity: UUID], changed: Bool) {
      if rows.count == previous.count, versions.count == rows.count {
        var allIdentical = true
        for index in rows.indices {
          if index & 63 == 0 { try Task.checkCancellation() }
          let row = rows[index]
          if previous[index] != row || versions[row.id] == nil {
            allIdentical = false
            break
          }
        }
        if allIdentical {
          return (versions, false)
        }
      }
      var byID: [EntryIdentity: TimelineEntryRow] = [:]
      byID.reserveCapacity(previous.count)
      for (index, row) in previous.enumerated() {
        if index & 63 == 0 { try Task.checkCancellation() }
        byID[row.id] = row
      }
      var changed = rows.count != previous.count
      var result: [EntryIdentity: UUID] = [:]
      result.reserveCapacity(rows.count)
      for (index, row) in rows.enumerated() {
        if index & 63 == 0 { try Task.checkCancellation() }
        let same = byID[row.id] == row
        if !same || (!changed && previous[index].id != row.id) { changed = true }
        result[row.id] = same ? versions[row.id] ?? UUID() : UUID()
      }
      return (result, changed)
    }
    let rowVersions = try versions(
      rows, previous: input.previousRows, versions: input.previousRowVersions)
    let localRows = localSearch ? projection.rows : []
    let localRowVersions = try versions(
      localRows, previous: input.previousLocalRows, versions: input.previousLocalRowVersions)
    let hasExposureUpdate =
      input.includeExposure && (!input.stateKnownUnchanged || rowVersions.changed)
    let exposure =
      hasExposureUpdate
      ? try TimelineExposureSnapshot.build(
        rows: rows, snapshot: input.snapshot, includeStatuses: input.includeExposureStatuses)
      : TimelineExposureSnapshot.empty
    let loadedPostCount: Int
    if !localSearch {
      loadedPostCount = 0
    } else if !filteredBySearch {
      loadedPostCount = matchingPostIDs.count
    } else if !localRowVersions.changed,
      let previousLoadedPostCount = input.previousLoadedPostCount
    {
      loadedPostCount = previousLoadedPostCount
    } else {
      loadedPostCount = LoadedPostSearch.count(projection.rows)
    }
    let aliases: [String: String]
    if let notificationAliases = notifications?.aliases, !notificationAliases.isEmpty {
      aliases = notificationAliases.merging(projection.aliases) { _, next in next }
    } else {
      aliases = projection.aliases
    }
    let pageRows = LoadedPostSearch.showsOriginalRows(for: query) ? localRows : rows
    let facts = TimelinePageFacts(pageRows, query: query, account: input.snapshot.binding.account)
    try Task.checkCancellation()
    return Self(
      rows: rows, rowsChanged: rowVersions.changed,
      localRowsChanged: localRowVersions.changed,
      stateChanged: input.stateKnownUnchanged ? false : state != input.previousState,
      localSearchRows: localRows,
      search: search,
      loadedPostCount: loadedPostCount,
      matchingPostCount: matchingPostIDs.count,
      aliases: aliases,
      indices: indices, ids: ids, orderedIDs: orderedIDs, focalEntry: focalEntry,
      hasFilteredReplies: keywords.hasFilteredReplies,
      removedIDs: input.previousRows.compactMap { indices[$0.id] == nil ? $0.id : nil },
      ownerHeader: ownerHeader, availableProfileOwner: availableOwner,
      containsPost: containsPost, newPostEntries: notice, keyboardTargets: keyboardTargets,
      exposure: exposure, hasExposureUpdate: hasExposureUpdate,
      rowVersions: rowVersions.versions, localRowVersions: localRowVersions.versions,
      facts: facts)
  }

  /// Returns whether a snapshot for the same binding and non-zero content revision changes only
  /// loading, generation, or viewport state so an already-installed presentation can be reused
  /// without rerunning `prepare`. All checks stay O(1) for page-sized collections.
  static func canReuse(from previous: TimelineSnapshot, to next: TimelineSnapshot) -> Bool {
    guard next.contentRevision != 0,
      previous.contentRevision == next.contentRevision,
      previous.binding == next.binding,
      sameReusableMetadata(from: previous, to: next)
    else { return false }
    if next.binding.query.timeline == .post, let owner = next.binding.query.owner {
      let id = PostIdentity(postID: owner)
      guard previous.deletedPosts.contains(id) == next.deletedPosts.contains(id) else {
        return false
      }
    }
    return true
  }

  /// Returns the single-post like/bookmark delta when `next` advances a `.home` slot directly
  /// from `previous`'s non-zero `contentRevision` without changing structural metadata,
  /// deletions, or the target post's visibility. All checks stay O(1).
  static func homePostInteractionDelta(
    from previous: TimelineSnapshot, to next: TimelineSnapshot
  ) -> TimelinePostInteractionDelta? {
    guard next.binding.query.timeline == .home,
      next.contentRevision != 0,
      let delta = next.postInteractionDelta,
      delta.previousContentRevision != 0,
      delta.previousContentRevision != next.contentRevision,
      previous.contentRevision == delta.previousContentRevision,
      previous.binding == next.binding,
      sameReusableMetadata(from: previous, to: next),
      !previous.deletedPosts.contains(delta.post),
      !next.deletedPosts.contains(delta.post),
      let previousPost = previous.posts[delta.post],
      let nextPost = next.posts[delta.post],
      previousPost.viewer.visibility == nextPost.viewer.visibility
    else { return nil }
    return delta
  }

  /// Incrementally updates only the rows changed by a single-post like/bookmark delta on `.home`.
  /// Returns `nil` to fall back to full `prepare(_:)` whenever order, duplicates, hiding,
  /// deduplication aliases, exposure content, or keyboard routing cannot be proven equivalent.
  @concurrent static func prepareHomePostInteraction(
    _ input: TimelineHomePostInteractionInput
  ) async throws -> TimelineHomePostInteractionUpdate? {
    try Task.checkCancellation()
    let query = input.snapshot.binding.query
    guard query.timeline == .home,
      input.previousRawRows.count == input.rawRows.count,
      input.previousRows.count == input.rowIndices.count,
      input.previousRows.count == input.rowIDs.count
    else { return nil }

    // The same post may be quoted or reposted many times. Check uniqueness and the
    // order of deduplication targets without scanning a prefix for every changed row.
    var rawPositions: [String: Int] = [:]
    rawPositions.reserveCapacity(input.rawRows.count)
    var changedRawIndices: [Int] = []
    for index in input.rawRows.indices {
      if index & 63 == 0 { try Task.checkCancellation() }
      let previousRaw = input.previousRawRows[index]
      let nextRaw = input.rawRows[index]
      guard previousRaw.id == nextRaw.id, nextRaw.id.query == query,
        rawPositions.updateValue(index, forKey: nextRaw.id.entryID) == nil
      else { return nil }
      if previousRaw != nextRaw {
        changedRawIndices.append(index)
      }
    }

    let stateChanged = reusableStateChanged(from: input.previousState, to: input.snapshot.state)
    guard !changedRawIndices.isEmpty else {
      return TimelineHomePostInteractionUpdate(updates: [], stateChanged: stateChanged)
    }

    var updates: [TimelineHomePostInteractionUpdate.RowUpdate] = []
    updates.reserveCapacity(changedRawIndices.count)

    for rawIndex in changedRawIndices {
      try Task.checkCancellation()
      let oldRaw = input.previousRawRows[rawIndex]
      let newRaw = input.rawRows[rawIndex]
      let oldProjected = try projectSingleHomeRow(
        oldRaw, snapshot: input.snapshot, options: input.options,
        feedKeywords: input.feedKeywords, replyKeywords: input.replyKeywords,
        hardLabor: input.hardLabor)
      let newProjected = try projectSingleHomeRow(
        newRaw, snapshot: input.snapshot, options: input.options,
        feedKeywords: input.feedKeywords, replyKeywords: input.replyKeywords,
        hardLabor: input.hardLabor)

      guard let oldRow = oldProjected, let newRow = newProjected else {
        guard oldProjected == nil,
          newProjected == nil,
          input.rowIndices[newRaw.id] == nil,
          input.anchorAliases[newRaw.id.entryID] == nil
        else { return nil }
        continue
      }

      guard oldRow.id == newRow.id,
        oldRow.pinned == newRow.pinned,
        oldRow.preservesContext == newRow.preservesContext,
        oldRow.purpose == newRow.purpose,
        oldRow.unread == newRow.unread,
        oldRow.windowGaps == newRow.windowGaps,
        oldRow.notificationSources == newRow.notificationSources,
        oldRow.focalChildID == newRow.focalChildID,
        oldRow.occurrences == newRow.occurrences,
        deduplicationPostID(of: oldRow) == deduplicationPostID(of: newRow),
        preservesHomeInteractionRowStructure(from: oldRow, to: newRow)
      else { return nil }

      guard let visibleIndex = input.rowIndices[newRow.id] else {
        guard input.options.deduplicate,
          let dedupPostID = deduplicationPostID(of: newRow),
          let representativeEntryID = input.anchorAliases[newRow.id.entryID],
          representativeEntryID != newRow.id.entryID,
          let representativeID = input.rowIDs[representativeEntryID],
          let representativeIndex = input.rowIndices[representativeID],
          input.previousRows.indices.contains(representativeIndex),
          deduplicationPostID(of: input.previousRows[representativeIndex]) == dedupPostID,
          let targetIndex = rawPositions[representativeEntryID], targetIndex < rawIndex,
          input.rawRows[targetIndex].id == representativeID
        else { return nil }
        continue
      }

      guard input.previousRows.indices.contains(visibleIndex),
        input.previousRows[visibleIndex] == oldRow,
        input.rowIDs[newRow.id.entryID] == newRow.id,
        input.anchorAliases[newRow.id.entryID] == nil
      else { return nil }

      if newRow == oldRow { continue }

      let newModuleTarget = TimelineKeyboardTargets.moduleTargets(in: newRow)
      let newRoute = TimelineKeyboardTargets.route(in: newRow, module: newModuleTarget)
      guard (oldRow.children.count > 1) == (input.keyboardTargets.modules[visibleIndex] != nil),
        newRoute == input.keyboardTargets.route(in: oldRow, at: visibleIndex)
      else {
        return nil
      }

      updates.append(
        TimelineHomePostInteractionUpdate.RowUpdate(
          index: visibleIndex,
          id: newRow.id,
          row: newRow,
          version: UUID(),
          keyboardModuleTarget: newModuleTarget))
    }

    try Task.checkCancellation()
    return TimelineHomePostInteractionUpdate(updates: updates, stateChanged: stateChanged)
  }

  /// Checks only the state fields permitted to change across a reusable snapshot, avoiding a
  /// main-actor deep comparison of `TimelineState.entries`.
  static func reusableStateChanged(from previous: TimelineState, to next: TimelineState) -> Bool {
    previous.generation != next.generation
      || previous.loads != next.loads
      || previous.viewport != next.viewport
      || previous.effect != next.effect
  }

  private static func projectSingleHomeRow(
    _ row: TimelineEntryRow,
    snapshot: TimelineSnapshot,
    options: ReadingProjectionOptions,
    feedKeywords: KeywordMatcher,
    replyKeywords: KeywordMatcher,
    hardLabor: HardLaborHandleMatcher
  ) throws -> TimelineEntryRow? {
    let keywords = try KeywordTimelineProjection(
      [row], snapshot: snapshot, feed: feedKeywords, replies: replyKeywords)
    guard !keywords.rows.isEmpty else { return nil }
    let hardLaborProjected = try HardLaborTimelineProjection(
      keywords.rows, query: snapshot.binding.query, matcher: hardLabor)
    var singleRowOptions = options
    singleRowOptions.deduplicate = false
    let reading = ReadingProjection(hardLaborProjected.rows, options: singleRowOptions)
    guard reading.rows.count <= 1 else { return nil }
    return reading.rows.first
  }

  private static func deduplicationPostID(of row: TimelineEntryRow) -> PostIdentity? {
    guard !row.preservesContext, row.children.count == 1,
      case .post(let post) = row.children[0].content, post.available
    else { return nil }
    return post.id
  }

  private static func preservesHomeInteractionRowStructure(
    from oldRow: TimelineEntryRow, to newRow: TimelineEntryRow
  ) -> Bool {
    guard oldRow.children.count == newRow.children.count else { return false }
    for index in oldRow.children.indices {
      let oldChild = oldRow.children[index]
      let newChild = newRow.children[index]
      guard oldChild.id == newChild.id else { return false }
      if oldChild == newChild { continue }
      guard case .post(let oldPost) = oldChild.content,
        case .post(let newPost) = newChild.content,
        oldPost.id == newPost.id,
        oldPost.owner == newPost.owner,
        oldPost.available == newPost.available,
        oldPost.text == newPost.text,
        oldPost.author?.name == newPost.author?.name,
        oldPost.author?.username == newPost.author?.username,
        oldPost.media == newPost.media,
        (oldPost.article == nil) == (newPost.article == nil)
      else { return false }
    }
    return true
  }

  private static func sameReusableMetadata(
    from previous: TimelineSnapshot, to next: TimelineSnapshot
  ) -> Bool {
    let old = previous.state
    let current = next.state
    return old.query == current.query
      && old.revision == current.revision
      && old.earlierWindow == current.earlierWindow
      && old.laterWindow == current.laterWindow
      && old.windowWasTrimmed == current.windowWasTrimmed
      && old.alert == current.alert
      && old.fetchedAt == current.fetchedAt
      && sameReadReceiptMetadata(old.lastRead, current.lastRead)
      && sameReadReceiptMetadata(old.lastRefresh, current.lastRefresh)
      && old.entries.count == current.entries.count
      && old.windowCheckpoints.count == current.windowCheckpoints.count
      && old.windowGaps.count == current.windowGaps.count
      && old.unreadEntries.count == current.unreadEntries.count
      && old.cursors.count == current.cursors.count
      && old.issues.count == current.issues.count
      && previous.posts.count == next.posts.count
      && previous.users.count == next.users.count
      && previous.relationships.count == next.relationships.count
      && previous.removedReposts.count == next.removedReposts.count
      && previous.deletedPosts.count == next.deletedPosts.count
      && previous.deletedLists.count == next.deletedLists.count
  }

  private static func sameReadReceiptMetadata(
    _ lhs: TimelineReadReceipt?, _ rhs: TimelineReadReceipt?
  ) -> Bool {
    lhs?.startedAt == rhs?.startedAt
      && lhs?.showLatest == rhs?.showLatest
      && lhs?.windowNavigation == rhs?.windowNavigation
      && lhs?.issues.count == rhs?.issues.count
  }
}

/// What a page reads from its rows on every body pass, worked out once with the rows.
nonisolated struct TimelinePageFacts: Sendable {
  /// The profile's or list's name, as its header gives it.
  var entityTitle: String?
  var listHeader: ListSummary?
  /// On a post's page, the account's own root post, whose replies it can manage.
  var managementRoot: PostIdentity?
  /// The posts the profile's header counts, where the header says.
  var ownerPostCount: Int?
  /// A user row shows the account itself.
  var showsAccount = false
  /// A shown row carries a window-gap marker on one of its children.
  var hasVisibleWindowGap = false
  /// On a post's page, compact facts for resolving `DetailRepliesEmptyState` without scanning rows.
  var detailRepliesEmptyState: DetailRepliesEmptyState.Facts?
  /// A profile's rows in the Popular order; nil where that order is the page's own.
  var popularRows: [TimelineEntryRow]?

  init() {}
  init(_ rows: [TimelineEntryRow], query: QueryIdentity, account: AccountRef) {
    let owner = query.owner
    let scansChildren =
      query.timeline == .user || query.timeline == .userName
      || query.timeline == .list || query.timeline == .community || query.timeline == .post
    for row in rows {
      if !hasVisibleWindowGap, !row.windowGaps.isEmpty,
        row.children.contains(where: { row.windowGaps.contains($0.id) })
      {
        hasVisibleWindowGap = true
      }
      guard scansChildren else { continue }
      for child in row.children {
        switch child.content {
        case .user(let user):
          if user.id.userID == account.id.userID { showsAccount = true }
          let named =
            query.timeline == .user
            ? user.id.userID == owner
            : query.timeline == .userName && owner != nil
              && user.username?.caseInsensitiveCompare(owner ?? "") == .orderedSame
          if named, entityTitle == nil { entityTitle = user.name }
          let counted =
            query.timeline == .user
            ? user.id.userID == owner : user.username?.lowercased() == owner?.lowercased()
          if counted, user.available, ownerPostCount == nil { ownerPostCount = user.posts }
        case .list(let list):
          if query.timeline == .list, list.id == owner, listHeader == nil { listHeader = list }
        case .community(let community):
          if query.timeline == .community, community.id == owner, entityTitle == nil {
            entityTitle = community.name
          }
        case .post(let post):
          if query.timeline == .post, managementRoot == nil, let id = post.id,
            id.postID == owner, post.available, post.author?.id.userID == account.id.userID,
            post.replyTo == nil
          {
            managementRoot = id
          }
        default: break
        }
      }
    }
    if query.timeline == .list { entityTitle = listHeader?.name }
    if query.timeline == .post, let owner {
      let detailFacts = DetailRepliesEmptyState.Facts(
        focal: PostIdentity(postID: owner), rows: rows)
      if detailFacts.canBeEmpty {
        detailRepliesEmptyState = detailFacts
      }
    }
    if [TimelineKind.user, .userName].contains(query.timeline), rows.count > 1 {
      popularRows = ProfilePostSorting.orderedRows(
        rows, sort: .popular, timeline: query.timeline, owner: owner)
    }
  }

  /// Your lists open with the lists you own or follow, before X's suggestions. Only a stable
  /// owner identity or X's own following flag counts; the read, its pages and its cursors are
  /// untouched, and rows keep their order within each group.
  static func ownListsFirst(_ rows: [TimelineEntryRow], owner: AccountRef) -> [TimelineEntryRow] {
    func yours(_ row: TimelineEntryRow) -> Bool {
      row.children.contains { child in
        guard case .list(let list) = child.content else { return false }
        return list.ownerID == owner.id.userID || list.following == true
      }
    }
    let first = rows.filter(yours)
    guard !first.isEmpty, first.count < rows.count else { return rows }
    return first + rows.filter { !yours($0) }
  }
}

nonisolated struct TimelineExposureSnapshot: Sendable {
  static let empty = TimelineExposureSnapshot(contents: [:], statuses: [:])
  private static let textOnlyKinds: Set<ReadingHistoryKind> = [.text]
  private static let articleOnlyKinds: Set<ReadingHistoryKind> = [.article]

  /// Named in the history list in place of the words a post does not have.
  static func linkTitle(article: ArticlePreview?, card: PostCard?) -> String? {
    var candidates = [article?.title, card?.title]
    if let card, let url = PostCardGeometry.visibleLinkURL(card) {
      candidates.append(PostCardGeometry.displayHost(card, url: url))
    }
    return candidates.compactMap(\.self).first { !$0.allSatisfy(\.isWhitespace) }
  }

  let contents: [PostIdentity: ReadingHistoryContent]
  let statuses: [PostIdentity: ReadingHistoryStatus]

  private init(
    contents: [PostIdentity: ReadingHistoryContent],
    statuses: [PostIdentity: ReadingHistoryStatus]
  ) {
    self.contents = contents
    self.statuses = statuses
  }

  init(rows: [TimelineEntryRow], snapshot: TimelineSnapshot) {
    self = Self.make(rows: rows, snapshot: snapshot, includeStatuses: true) {}
  }

  static func build(
    rows: [TimelineEntryRow], snapshot: TimelineSnapshot, includeStatuses: Bool = true
  ) throws -> Self {
    try make(rows: rows, snapshot: snapshot, includeStatuses: includeStatuses) {
      try Task.checkCancellation()
    }
  }

  private static func make(
    rows: [TimelineEntryRow], snapshot: TimelineSnapshot, includeStatuses: Bool,
    checkpoint: () throws -> Void
  ) rethrows -> Self {
    var contents: [PostIdentity: ReadingHistoryContent] = [:]
    contents.reserveCapacity(rows.count)
    for (index, row) in rows.enumerated() {
      if index & 63 == 0 { try checkpoint() }
      for child in row.children {
        guard case .post(let post) = child.content, post.available, let id = post.id else {
          continue
        }
        let kinds: Set<ReadingHistoryKind>
        if post.media.isEmpty {
          kinds = post.article != nil ? articleOnlyKinds : textOnlyKinds
        } else {
          var collected: Set<ReadingHistoryKind> = []
          collected.reserveCapacity(post.media.count + (post.article != nil ? 1 : 0))
          for media in post.media {
            switch media.kind {
            case .image: collected.insert(.photo)
            case .video: collected.insert(.video)
            case .animatedGIF: collected.insert(.gif)
            case .unknown: collected.insert(.unknown)
            }
          }
          if post.article != nil { collected.insert(.article) }
          kinds = collected
        }
        let text = post.text.map { String($0.characters) }
        contents[id] = ReadingHistoryContent(
          text: text, authorName: post.author?.name,
          authorHandle: post.author?.username, kinds: kinds,
          language: post.language ?? post.translation?.sourceLanguage,
          isReply: post.replyTo != nil
            || (row.id.query.timeline == .post && id.postID != row.id.query.owner),
          linkTitle: text?.allSatisfy(\.isWhitespace) == false
            ? nil : linkTitle(article: post.article, card: post.card))
      }
    }
    var statuses: [PostIdentity: ReadingHistoryStatus] = [:]
    if includeStatuses {
      func inspect(_ item: TimelineItemContent) {
        guard case .post(let reference, let repost) = item else { return }
        switch repost?.original ?? reference {
        case .unavailable(let id?, _), .tombstone(let id?, _): statuses[id] = .unavailable
        default: break
        }
      }
      for (index, entry) in snapshot.state.entries.enumerated() {
        if index & 63 == 0 { try checkpoint() }
        switch entry.content {
        case .item(let item): inspect(item)
        case .module(let children):
          for child in children { inspect(child.content) }
        }
      }
      for (id, post) in snapshot.posts {
        if let visibility = post.viewer.visibility, visibility != .visible {
          statuses[id] = .unavailable
        }
      }
      for id in snapshot.deletedPosts { statuses[id] = .deleted }
    }
    return Self(contents: contents, statuses: statuses)
  }
}
