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
  var feedKeywords: KeywordMatcher = .empty
  var replyKeywords: KeywordMatcher = .empty
  var hardLabor: HardLaborHandleMatcher = .empty
  var previousRowVersions: [EntryIdentity: UUID] = [:]
  var previousLocalRowVersions: [EntryIdentity: UUID] = [:]
}

/// All page-sized work finishes before the main actor installs a presentation.
nonisolated struct TimelinePresentation: Sendable {
  let rows: [TimelineEntryRow]
  let rowsChanged: Bool
  let localRowsChanged: Bool
  let stateChanged: Bool
  let localSearchRows: [TimelineEntryRow]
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
  let keyboardPosts: [EntryIdentity: PostRowModel]
  let keyboardRoutes: [EntryIdentity: AppRoute]
  let exposure: TimelineExposureSnapshot
  let rowVersions: [EntryIdentity: UUID]
  let localRowVersions: [EntryIdentity: UUID]
  let facts: TimelinePageFacts

  @concurrent static func prepare(_ input: TimelinePresentationInput) async throws -> Self {
    try Task.checkCancellation()
    let query = input.snapshot.binding.query
    let keywords = try KeywordTimelineProjection(
      input.rawRows, snapshot: input.snapshot, feed: input.feedKeywords,
      replies: input.replyKeywords)
    let hardLabor = try HardLaborTimelineProjection(
      keywords.rows, query: query, matcher: input.hardLabor)
    let notifications = NotificationGrouping(hardLabor.rows)
    let projection = ReadingProjection(notifications.rows, options: input.options)
    let localSearch = query.timeline == .bookmarks || query.timeline == .community
    var rows =
      localSearch
      ? LoadedPostSearch.filter(projection.rows, text: input.searchText) : projection.rows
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
    var ids: [String: EntryIdentity] = [:]
    var orderedIDs: [EntryIdentity] = []
    var visiblePosts: Set<EntryIdentity> = []
    var ownerHeader = false
    var availableOwner = false
    var containsPost = false
    var keyboardPosts: [EntryIdentity: PostRowModel] = [:]
    var keyboardRoutes: [EntryIdentity: AppRoute] = [:]
    for (index, row) in rows.enumerated() {
      try Task.checkCancellation()
      indices[row.id] = index
      ids[row.id.entryID] = row.id
      orderedIDs.append(row.id)
      keyboardPosts[row.id] = TimelineKeyboardFocus.post(in: row)
      keyboardRoutes[row.id] = TimelineKeyboardFocus.destination(in: row)
      for child in row.children {
        switch child.content {
        case .post(let post):
          containsPost = true
          if post.available { visiblePosts.insert(row.id) }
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
    }
    let previousPosts = Set(
      input.previousRows.compactMap { row -> EntryIdentity? in
        row.children.contains {
          if case .post(let post) = $0.content { return post.available }
          return false
        } ? row.id : nil
      })
    var notice = input.newPostEntries
    let state = input.snapshot.state
    if !input.noticeDismissed, query.timeline != .post,
      state.lastRefresh?.startedAt != input.previousState?.lastRefresh?.startedAt,
      !previousPosts.isEmpty, state.lastRefresh?.showLatest != true,
      state.lastRead?.windowNavigation != true
    {
      if let boundary = rows.firstIndex(where: { previousPosts.contains($0.id) }) {
        notice.formUnion(Set(rows[..<boundary].map(\.id)).intersection(visiblePosts))
      } else {
        // Replacing local placeholders with server entries proves no new prefix.
        notice = []
      }
    }
    if state.lastRefresh?.showLatest == true || state.lastRead?.windowNavigation == true {
      notice = []
    }
    notice.formIntersection(visiblePosts)
    let exposure = TimelineExposureSnapshot(rows: rows, snapshot: input.snapshot)
    // One comparison per row gives both each row's version and whether the list changed.
    func versions(
      _ rows: [TimelineEntryRow], previous: [TimelineEntryRow], versions: [EntryIdentity: UUID]
    ) -> (versions: [EntryIdentity: UUID], changed: Bool) {
      let byID = Dictionary(uniqueKeysWithValues: previous.map { ($0.id, $0) })
      var changed = rows.count != previous.count
      var result: [EntryIdentity: UUID] = [:]
      result.reserveCapacity(rows.count)
      for (index, row) in rows.enumerated() {
        let same = byID[row.id] == row
        if !same || (!changed && previous[index].id != row.id) { changed = true }
        result[row.id] = same ? versions[row.id] ?? UUID() : UUID()
      }
      return (result, changed)
    }
    let rowVersions = versions(
      rows, previous: input.previousRows, versions: input.previousRowVersions)
    let localRows = localSearch ? projection.rows : []
    let localRowVersions = versions(
      localRows, previous: input.previousLocalRows, versions: input.previousLocalRowVersions)
    let facts = TimelinePageFacts(rows, query: query, account: input.snapshot.binding.account)
    try Task.checkCancellation()
    return Self(
      rows: rows, rowsChanged: rowVersions.changed,
      localRowsChanged: localRowVersions.changed,
      stateChanged: state != input.previousState,
      localSearchRows: localSearch ? projection.rows : [],
      loadedPostCount: localSearch ? LoadedPostSearch.count(projection.rows) : 0,
      matchingPostCount: LoadedPostSearch.count(rows),
      aliases: notifications.aliases.merging(projection.aliases) { _, next in next },
      indices: indices, ids: ids, orderedIDs: orderedIDs, focalEntry: focalEntry,
      hasFilteredReplies: keywords.hasFilteredReplies,
      removedIDs: input.previousRows.compactMap { indices[$0.id] == nil ? $0.id : nil },
      ownerHeader: ownerHeader, availableProfileOwner: availableOwner,
      containsPost: containsPost, newPostEntries: notice, keyboardPosts: keyboardPosts,
      keyboardRoutes: keyboardRoutes, exposure: exposure,
      rowVersions: rowVersions.versions, localRowVersions: localRowVersions.versions,
      facts: facts)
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
  /// A profile's rows in the Popular order; nil where that order is the page's own.
  var popularRows: [TimelineEntryRow]?

  init() {}
  init(_ rows: [TimelineEntryRow], query: QueryIdentity, account: AccountRef) {
    let owner = query.owner
    for row in rows {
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
  let contents: [PostIdentity: ReadingHistoryContent]
  let statuses: [PostIdentity: ReadingHistoryStatus]

  init(rows: [TimelineEntryRow], snapshot: TimelineSnapshot) {
    var contents: [PostIdentity: ReadingHistoryContent] = [:]
    for row in rows {
      for child in row.children {
        guard case .post(let post) = child.content, post.available, let id = post.id else {
          continue
        }
        var kinds = Set(
          post.media.map { media -> ReadingHistoryKind in
            switch media.kind {
            case .image: .photo
            case .video: .video
            case .animatedGIF: .gif
            case .unknown: .unknown
            }
          })
        if post.article != nil { kinds.insert(.article) }
        if kinds.isEmpty { kinds.insert(.text) }
        contents[id] = ReadingHistoryContent(
          text: post.text.map { String($0.characters) }, authorName: post.author?.name,
          authorHandle: post.author?.username, kinds: kinds)
      }
    }
    self.contents = contents
    var statuses: [PostIdentity: ReadingHistoryStatus] = [:]
    func inspect(_ item: TimelineItemContent) {
      guard case .post(let reference, let repost) = item else { return }
      switch repost?.original ?? reference {
      case .unavailable(let id?, _), .tombstone(let id?, _): statuses[id] = .unavailable
      default: break
      }
    }
    for entry in snapshot.state.entries {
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
    self.statuses = statuses
  }
}
