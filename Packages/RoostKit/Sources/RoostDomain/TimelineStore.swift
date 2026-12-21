public import Foundation
public import RoostIdentity

/// Selects how much entity projection a `TimelineStore` observer receives on each snapshot.
/// Default public `snapshots(_:)` and single-shot `snapshot(_:)` always deliver `.full`.
package enum TimelineSnapshotScope: Sendable, Equatable {
  /// Full entity dictionaries (`posts`, `users`, `relationships`) for normal UI pages.
  case full
  /// `TimelineState` and tombstones without building or retaining entity dictionaries.
  case stateOnly
  /// `TimelineState`, tombstones, and only the binding account's own `UserRecord` and
  /// `UserRelationship` when referenced by the page.
  case ownProfileHeader
}

/// Single actor owning live timeline state and the entity cache across all bound timeline slots.
/// Enforces account/session/query generation ownership before committing any load, tracks per-
/// direction pagination state (`refresh`, `prepend`, `append`, `middle`, `module`) independently,
/// and applies confirmed deletions/edits atomically with entity updates so late reads cannot
/// resurrect deleted posts or cross account boundaries.
public actor TimelineStore {
  private static let retainedIssueLimit = 256
  private var bindings: [UUID: TimelineBinding] = [:]
  private var activeLookups: [UUID: AccountID] = [:]
  private var replays: [UUID: UUID] = [:]
  private var states: [UUID: TimelineState] = [:]
  private var accountGenerations: [AccountID: UInt64] = [:]
  private var retiredGenerations: [AccountID: UInt64] = [:]
  private var observedRemovalEpochs: [AccountID: UInt64] = [:]
  private var credentialRevisions: [AccountID: UInt64] = [:]
  private var entities: EntityStore
  private var references: [UUID: TimelineEntityReferences] = [:]
  private var contentRevisionCounter: UInt64 = 0
  private var contentRevisions: [UUID: UInt64] = [:]
  private struct CachedEntityProjection {
    let binding: TimelineBinding
    let contentRevision: UInt64
    let posts: [PostIdentity: PostProjection]
    let users: [UserIdentity: UserRecord]
    let relationships: [UserIdentity: UserRelationship]
  }
  private var cachedProjections: [UUID: CachedEntityProjection] = [:]
  private var postInteractionDeltas: [UUID: TimelinePostInteractionDelta] = [:]
  package private(set) var snapshotProjectionBuildCount: UInt64 = 0
  package var cachedProjectionCount: Int { cachedProjections.count }
  private var removedReposts: [AccountID: Set<PostIdentity>] = [:]
  private var deletedPosts: [AccountID: Set<PostIdentity>] = [:]
  private var deletedLists: [AccountID: Set<String>] = [:]
  private var changedLists:
    [AccountID: [String: (list: ListSummary, at: ContinuousClock.Instant)]] = [:]

  private var order: UInt64 = 0
  private let observations: RequestObservationClock
  private let credentialAuthority: CredentialRevisionAuthority?
  private struct Observer {
    let binding: TimelineBinding
    let scope: TimelineSnapshotScope
    let continuation: AsyncStream<TimelineSnapshot>.Continuation
  }
  private var observers: [UUID: Observer] = [:]
  public init(
    retention: TimelineEntityRetention = TimelineEntityRetention(),
    observations: RequestObservationClock = RequestObservationClock(),
    credentialAuthority: CredentialRevisionAuthority? = nil
  ) {
    entities = EntityStore(retention: retention)
    self.observations = observations
    self.credentialAuthority = credentialAuthority
  }

  public func bind(slotID: UUID, query: QueryIdentity, account: AccountRef) throws
    -> TimelineBinding
  {
    invalidateRemovedStateIfNeeded(for: account.id)
    guard query.account == account.id,
      !isRetired(account),
      credentialAuthority?.isSessionCurrent(account: account) ?? true,
      account.sessionGeneration >= (accountGenerations[account.id] ?? 0)
    else { throw OwnershipError.superseded }
    synchronizeAccount(account)
    if let old = bindings[slotID], old.query == query, old.account == account { return old }
    for (id, observer) in observers where observer.binding.slotID == slotID {
      observer.continuation.finish()
      observers.removeValue(forKey: id)
    }
    cachedProjections.removeValue(forKey: slotID)
    postInteractionDeltas.removeValue(forKey: slotID)
    if let old = bindings[slotID] {
      references.removeValue(forKey: slotID)
      entities.retain(nil, binding: slotID, account: old.account.id)
      entities.prune(account: old.account.id)
    }
    let binding = TimelineBinding(slotID: slotID, identity: UUID(), query: query, account: account)
    bindings[slotID] = binding
    states[slotID] = TimelineState(query: query)
    refreshReferences(binding)
    return binding
  }

  private func isRetired(_ account: AccountRef) -> Bool {
    if let retired = retiredGenerations[account.id] {
      return account.sessionGeneration <= retired
    }
    return false
  }

  private func invalidateRemovedStateIfNeeded(for account: AccountID) {
    let currentEpoch = credentialAuthority?.removalEpoch(for: account) ?? 0
    guard currentEpoch > (observedRemovalEpochs[account] ?? 0) else { return }
    observedRemovalEpochs[account] = currentEpoch
    removeAccount(account)
  }

  private func validateSession(_ account: AccountRef) throws {
    invalidateRemovedStateIfNeeded(for: account.id)
    guard !isRetired(account),
      credentialAuthority?.isSessionCurrent(account: account) ?? true,
      accountGenerations[account.id] == account.sessionGeneration
    else { throw OwnershipError.superseded }
  }

  public func synchronizeAccount(_ account: AccountRef) {
    invalidateRemovedStateIfNeeded(for: account.id)
    guard !isRetired(account),
      credentialAuthority?.isSessionCurrent(account: account) ?? true,
      account.sessionGeneration >= (accountGenerations[account.id] ?? 0)
    else { return }
    if let previous = accountGenerations[account.id], previous != account.sessionGeneration {
      retiredGenerations[account.id] = max(retiredGenerations[account.id] ?? 0, previous)
      entities.resetConversationObservations(account.id)
      cachedProjections = cachedProjections.filter { $0.value.binding.account.id != account.id }
      for binding in bindings.values where binding.account.id == account.id {
        postInteractionDeltas.removeValue(forKey: binding.slotID)
      }
      activeLookups = activeLookups.filter { $0.value != account.id }
      credentialRevisions.removeValue(forKey: account.id)
    }
    accountGenerations[account.id] = account.sessionGeneration
    for binding in bindings.values
    where binding.account.id == account.id && binding.account != account {
      unbind(binding)
    }
  }

  private func validate(_ binding: TimelineBinding) throws {
    try validateSession(binding.account)
    guard bindings[binding.slotID] == binding else { throw OwnershipError.superseded }
  }
  private func nextOrder() throws -> UInt64 {
    guard order < UInt64.max else { throw TimelineError.revisionExhausted }
    order += 1
    return order
  }

  public func begin(
    _ direction: LoadDirection, binding: TimelineBinding, allowExhausted: Bool = false,
    showLatest: Bool = false
  ) throws -> TimelineLoadTicket {
    try begin(
      direction, binding: binding, allowExhausted: allowExhausted, showLatest: showLatest,
      checkpoint: nil)
  }

  public func beginWindow(_ binding: TimelineBinding, later: Bool = false) throws
    -> TimelineLoadTicket
  {
    try validate(binding)
    guard let state = states[binding.slotID],
      let checkpoint = later ? state.laterWindow : state.earlierWindow,
      state.windowCheckpoints.contains(checkpoint)
    else { throw TimelineError.missingCursor }
    switch checkpoint.direction {
    case .refresh: guard checkpoint.cursor == nil else { throw TimelineError.wrongQuery }
    case .append, .module: guard checkpoint.cursor != nil else { throw TimelineError.missingCursor }
    default: throw TimelineError.wrongQuery
    }
    return try begin(
      checkpoint.direction, binding: binding, allowExhausted: true, showLatest: false,
      checkpoint: checkpoint)
  }

  private func begin(
    _ direction: LoadDirection, binding: TimelineBinding, allowExhausted: Bool,
    showLatest: Bool, checkpoint: TimelineWindowCheckpoint?
  ) throws -> TimelineLoadTicket {
    try validate(binding)
    guard !showLatest || (direction == .refresh && checkpoint == nil) else {
      throw TimelineError.wrongQuery
    }
    // A ranked Following list is never merged with a new ranking: every refresh replaces it
    // and returns to its top, whatever asked for the read.
    let showLatest =
      showLatest
      || (direction == .refresh && checkpoint == nil && binding.query.isFollowingPopular)
    guard var state = states[binding.slotID] else { throw OwnershipError.superseded }
    if state.loads[direction] == .exhausted && !allowExhausted { throw TimelineError.exhausted }
    if direction == .refresh || checkpoint != nil {
      guard state.generation < UInt64.max else { throw TimelineError.revisionExhausted }
      state.generation += 1
      state.loads.removeAll()
    }
    let replacesWindow =
      direction == .refresh && checkpoint == nil
      && (showLatest || (state.fetchedAt == nil && state.windowWasTrimmed))
    let cursor =
      checkpoint == nil
      ? (replacesWindow ? nil : state.cursors[direction.cursorKey])
      : checkpoint?.cursor
    switch direction {
    case .append: guard cursor != nil else { throw TimelineError.missingCursor }
    case .middle(let id):
      guard cursor != nil, state.entries.contains(where: { TimelineReducer.isGap($0, id: id) })
      else { throw TimelineError.missingCursor }
    case .module(let id):
      guard cursor != nil,
        state.entries.contains(where: {
          if case .module = $0.content { return $0.id.entryID == id }
          return false
        })
      else { throw TimelineError.missingCursor }
    case .refresh, .prepend: break
    }
    let target: TimelineEntry?
    switch direction {
    case .middle(let id): target = state.entries.first { TimelineReducer.isGap($0, id: id) }
    case .module(let id): target = state.entries.first { $0.id.entryID == id }
    default: target = nil
    }
    let ticket = TimelineLoadTicket(
      binding: binding, requestID: UUID(), startedAt: .now, generation: state.generation,
      order: try nextOrder(),
      conversationMuteObservation: try observations.begin(binding.account),
      direction: direction, cursor: cursor, target: target, windowCheckpoint: checkpoint,
      showLatest: showLatest, replacesWindow: replacesWindow)
    state.loads[direction] = .loading(ticket.requestID)
    states[binding.slotID] = state
    publish(binding)
    return ticket
  }

  private func validate(_ ticket: TimelineLoadTicket, lease: RequestLease? = nil) throws {
    try validate(ticket.binding)
    guard ticket.conversationMuteObservation.owner == ticket.binding.account,
      let state = states[ticket.binding.slotID], state.generation == ticket.generation,
      state.loads[ticket.direction] == .loading(ticket.requestID)
    else { throw OwnershipError.superseded }
    if ticket.showLatest || ticket.replacesWindow {
      guard ticket.direction == .refresh, ticket.windowCheckpoint == nil, ticket.cursor == nil
      else { throw TimelineError.wrongQuery }
    }
    if let lease {
      guard lease.credential.account == ticket.binding.account,
        lease.queryGeneration == ticket.generation,
        lease.credential.revision >= (credentialRevisions[ticket.binding.account.id] ?? 0),
        credentialAuthority?.isCurrent(
          account: ticket.binding.account, revision: lease.credential.revision) ?? true
      else { throw OwnershipError.superseded }
    }
    switch ticket.direction {
    case .append where ticket.binding.query.isFollowingPopular && ticket.windowCheckpoint == nil:
      // A further page belongs to the ranking that handed out its cursor. Once a refresh has
      // replaced that ranking, the page would mix two orders, so it is dropped.
      guard state.cursors[.bottom] == ticket.cursor else { throw OwnershipError.superseded }
    case .middle, .module:
      guard
        ticket.windowCheckpoint != nil
          || state.cursors[ticket.direction.cursorKey] == ticket.cursor,
        let target = ticket.target,
        state.entries.first(where: { $0.id == target.id }) == target
      else { throw OwnershipError.superseded }
    default: break
    }
  }

  private static func hasNonCursorContent(_ entry: TimelineEntry) -> Bool {
    switch entry.content {
    case .item(.cursor): false
    case .item: true
    case .module(let children):
      children.contains {
        if case .cursor = $0.content { false } else { true }
      }
    }
  }

  private static func hasNonCursorContent(_ patch: TimelinePatch) -> Bool {
    patch.instructions.contains { instruction in
      switch instruction {
      case .add(let entries): entries.contains(where: hasNonCursorContent)
      case .replace(_, let entry), .pin(let entry): hasNonCursorContent(entry)
      default: false
      }
    }
  }

  public func commit(
    _ batch: NormalizedBatch, ticket: TimelineLoadTicket, lease: RequestLease, now: Date = Date()
  ) throws {
    try Task.checkCancellation()
    try validate(ticket, lease: lease)
    guard batch.patch.query == ticket.binding.query, batch.patch.direction == ticket.direction,
      let old = states[ticket.binding.slotID]
    else { throw TimelineError.wrongQuery }
    var patch = batch.patch
    let patchClears = patch.instructions.contains {
      if case .clear = $0 { true } else { false }
    }
    if ticket.direction == .refresh, ticket.replacesWindow {
      let hasExistingContent = old.entries.contains(where: Self.hasNonCursorContent)
      if !patchClears, !hasExistingContent || Self.hasNonCursorContent(patch) {
        patch = TimelinePatch(
          query: patch.query, direction: patch.direction,
          instructions: [.clear] + patch.instructions, cursors: patch.cursors)
      }
    } else if ticket.direction == .refresh,
      old.entries.contains(where: { $0.id.entryID == "local-detail" }),
      !patchClears
    {
      patch = TimelinePatch(
        query: patch.query, direction: patch.direction,
        instructions: [.remove(["local-detail"])] + patch.instructions, cursors: patch.cursors)
    }
    var base = old
    if let checkpoint = ticket.windowCheckpoint {
      base.entries = TimelineWindow.contextEntries(in: old)
      if case .module(let id) = checkpoint.direction,
        !base.entries.contains(where: { $0.id.entryID == id }),
        var module = old.entries.first(where: { $0.id.entryID == id })
      {
        module.content = .module([])
        base.entries.append(module)
      }
      base.cursors.removeAll()
      base.loads.removeAll()
      base.progress.removeAll()
      base.cursorProgressHistory.removeAll()
      base.noContentPages.removeAll()
      base.windowGaps.removeAll()
      base.laterWindow = nil
      if let index = base.windowCheckpoints.firstIndex(of: checkpoint) {
        base.earlierWindow = index > 0 ? base.windowCheckpoints[index - 1] : nil
        base.windowCheckpoints = Array(base.windowCheckpoints.prefix(index + 1))
      }
    }
    var next = try TimelineReducer.apply(
      patch, to: base, requestCursor: ticket.cursor,
      windowDirection: ticket.windowCheckpoint == nil ? nil : .refresh,
      windowStart: ticket.windowCheckpoint)
    if let checkpoint = ticket.windowCheckpoint {
      let entry = next.entries.first { $0.id.entryID == checkpoint.entryID } ?? next.entries.first
      next.viewport = entry.map { ViewportAnchor(entryID: $0.id.entryID, offset: 0) }
      next.effect = .fallback(next.viewport)
    }
    if let checkpoint = ticket.windowCheckpoint, checkpoint.direction != .refresh,
      !base.entries.isEmpty
    {
      next.windowGaps[checkpoint.entryID, default: []].insert(
        checkpoint.childID ?? checkpoint.entryID)
    }
    if ticket.showLatest, ticket.direction == .refresh {
      next.viewport = nil
      next.effect = .fallback(nil)
    }
    projectLists(&next, account: ticket.binding.account.id, readStartedAt: ticket.startedAt)
    let prepared = try entities.prepare(
      batch.entities, account: ticket.binding.account.id, order: ticket.order,
      muteObservation: batch.requestObservation ?? ticket.conversationMuteObservation,
      protecting: deletedPosts[ticket.binding.account.id] ?? [])
    let progress = Self.progress(in: next, direction: ticket.direction)
    // An append that leaves the Bottom cursor and the last entries where they were ends that
    // direction (TIMELINE-02), even right after a refresh; other directions compare with their
    // own previous load.
    let before =
      ticket.windowCheckpoint != nil
      ? nil
      : ticket.direction == .append
        ? Self.progress(in: old, direction: .append) : old.progress[ticket.direction]
    if ticket.direction == .refresh {
      next.cursorProgressHistory.removeAll()
      next.noContentPages.removeAll()
    }
    var history = next.cursorProgressHistory[ticket.direction] ?? []
    if let before, history.isEmpty { history.append(before) }
    let unchangedContent = before?.entries.elementsEqual(progress.entries, by: ==) == true
    let emptyPages = unchangedContent ? (next.noContentPages[ticket.direction] ?? 0) + 1 : 0
    if next.loads[ticket.direction] != .exhausted {
      // Repeated boundary + cursor states include two-page cycles. A finite no-content
      // budget also bounds a hostile stream of unique cursor-only pages.
      if ticket.direction != .refresh
        && (before == progress || history.contains(progress) || emptyPages >= 32)
      {
        next.loads[ticket.direction] = .exhausted
      } else {
        next.loads[ticket.direction] = .idle
      }
    }
    next.progress[ticket.direction] = progress
    next.cursorProgressHistory[ticket.direction] = Array((history + [progress]).suffix(32))
    next.noContentPages[ticket.direction] = emptyPages
    next.issues = Array((next.issues + batch.issues).suffix(Self.retainedIssueLimit))
    next.lastRead = TimelineReadReceipt(
      startedAt: ticket.startedAt, issues: batch.issues, showLatest: ticket.showLatest,
      windowNavigation: ticket.windowCheckpoint != nil)
    if ticket.direction == .refresh {
      next.fetchedAt = now
      next.lastRefresh = next.lastRead
    }
    next.revision = try nextOrder()
    try Task.checkCancellation()
    entities.commit(prepared)
    credentialRevisions[ticket.binding.account.id] = max(
      credentialRevisions[ticket.binding.account.id] ?? 0, lease.credential.revision)
    states[ticket.binding.slotID] = next
    publishAffected(
      account: ticket.binding.account.id, posts: prepared.changedPosts,
      users: prepared.changedUsers,
      including: [ticket.binding.slotID])
  }

  private static func progress(in state: TimelineState, direction: LoadDirection) -> CursorProgress
  {
    let entries: [TimelineEntry]
    switch direction {
    case .refresh, .prepend: entries = Array(state.entries.filter { !$0.pinned }.prefix(2))
    case .append: entries = Array(state.entries.filter { !$0.pinned }.suffix(2))
    case .middle(let id):
      if let index = state.entries.firstIndex(where: { TimelineReducer.isGap($0, id: id) }) {
        entries = Array(state.entries[max(0, index - 1)...min(state.entries.count - 1, index + 1)])
      } else {
        entries = []
      }
    case .module(let id): entries = state.entries.filter { $0.id.entryID == id }
    }
    var context = entries.map { ($0.id.entryID, $0.sortIndex) }
    for entry in entries {
      if case .module(let children) = entry.content {
        context += children.map { ($0.id, entry.sortIndex) }
      }
    }
    return CursorProgress(cursor: state.cursors[direction.cursorKey], entries: context)
  }

  public func seedEntityPage(_ binding: TimelineBinding, archive: TimelineArchive? = nil) throws
    -> Bool
  {
    try validate(binding)
    guard var state = states[binding.slotID], state.entries.isEmpty else { return false }
    if let archive {
      guard archive.query.account == binding.account.id else { throw TimelineError.wrongQuery }
      try archive.validate()
    }
    let prepared = try entities.prepare(
      archive?.entityDelta ?? EntityDelta(), account: binding.account.id, order: 0,
      deleting: (archive?.deletedPosts ?? []).subtracting(deletedPosts[binding.account.id] ?? []),
      protecting: deletedPosts[binding.account.id] ?? [])
    let item: TimelineItemContent
    if state.query.timeline == .post, let id = state.query.owner {
      let post = PostIdentity(postID: id)
      guard let record = entities.post(account: binding.account.id, id: post, prepared: prepared)
      else { return false }
      let repost = record.repost.map {
        RepostContext(outerPost: post, actor: record.author, original: $0)
      }
      item = .post(.present(post), repost: repost)
    } else if [TimelineKind.user, .userName].contains(state.query.timeline),
      let owner = state.query.owner
    {
      let user =
        state.query.timeline == .user
        ? entities.user(
          account: binding.account.id, id: UserIdentity(userID: owner), prepared: prepared)
        : entities.user(account: binding.account.id, username: owner, prepared: prepared)
      guard let user else { return false }
      item = .user(user.id)
    } else {
      return false
    }
    // A local detail projection is not a server timeline entry or pagination cursor.
    state.entries = [
      TimelineEntry(
        id: EntryIdentity(query: state.query, entryID: "local-detail"), sortIndex: "local",
        content: .item(item))
    ]
    state.effect = .none
    entities.commit(prepared)
    if let archive {
      let beforeReposts = removedReposts[binding.account.id]?.count ?? 0
      let beforeDeleted = deletedPosts[binding.account.id]?.count ?? 0
      removedReposts[binding.account.id, default: []].formUnion(archive.removedReposts ?? [])
      deletedPosts[binding.account.id, default: []].formUnion(archive.deletedPosts ?? [])
      if (removedReposts[binding.account.id]?.count ?? 0) != beforeReposts
        || (deletedPosts[binding.account.id]?.count ?? 0) != beforeDeleted
      {
        bumpAllContentRevisions(account: binding.account.id)
      }
    }
    states[binding.slotID] = state
    publishAffected(
      account: binding.account.id, posts: prepared.changedPosts, users: prepared.changedUsers,
      including: [binding.slotID])
    return true
  }

  public func beginReplay(_ binding: TimelineBinding) throws -> TimelineReplayTicket {
    try validate(binding)
    guard let state = states[binding.slotID], state.entries.isEmpty else {
      throw OwnershipError.superseded
    }
    let id = UUID()
    replays[binding.slotID] = id
    return TimelineReplayTicket(binding: binding, generation: state.generation, id: id)
  }

  public func replay(_ archive: TimelineArchive, ticket: TimelineReplayTicket) throws {
    try archive.validate()
    var archive = archive
    // Only a rebuilt window needs checking again; an archive that already fits is unchanged.
    if let bounded = archive.boundedWindowIfTrimmed() {
      try bounded.validate()
      archive = bounded
    }
    try Task.checkCancellation()
    try validate(ticket.binding)
    guard archive.query == ticket.binding.query,
      replays[ticket.binding.slotID] == ticket.id,
      var state = states[ticket.binding.slotID], state.generation == ticket.generation,
      state.entries.isEmpty, state.fetchedAt == nil
    else { throw OwnershipError.superseded }
    // Cached values can fill unknown fields, but can never overwrite live network fields.
    let prepared = try entities.prepare(
      archive.entityDelta, account: archive.query.account, order: 0,
      deleting: (archive.deletedPosts ?? []).subtracting(deletedPosts[archive.query.account] ?? []),
      protecting: deletedPosts[archive.query.account] ?? [])
    state.entries = archive.entries
    state.unreadEntries = archive.unreadEntries ?? [:]
    state.cursors = archive.cursors
    state.windowCheckpoints = archive.windowCheckpoints ?? []
    state.earlierWindow = archive.earlierWindow
    state.laterWindow = archive.laterWindow
    state.windowGaps = archive.windowGaps ?? [:]
    state.windowWasTrimmed = archive.windowWasTrimmed ?? false
    for direction in archive.exhaustedDirections ?? [] { state.loads[direction] = .exhausted }
    projectLists(
      &state, account: archive.query.account, readStartedAt: nil,
      additionalDeletions: archive.deletedLists ?? [])
    state.fetchedAt = archive.fetchedAt
    var replayedViewport = archive.viewport
    if archive.query.flattensMediaModules {
      Self.flattenLegacyMediaModules(in: &state, viewport: &replayedViewport)
    }
    state.viewport =
      replayedViewport.flatMap { anchor in
        state.entries.contains { $0.id.entryID == anchor.entryID } ? anchor : nil
      } ?? state.entries.first.map { ViewportAnchor(entryID: $0.id.entryID, offset: 0) }
    state.effect = .none
    try Task.checkCancellation()
    entities.commit(prepared)
    deletedLists[archive.query.account, default: []].formUnion(archive.deletedLists ?? [])
    let beforeReposts = removedReposts[archive.query.account]?.count ?? 0
    let beforeDeleted = deletedPosts[archive.query.account]?.count ?? 0
    removedReposts[archive.query.account, default: []].formUnion(archive.removedReposts ?? [])
    deletedPosts[archive.query.account, default: []].formUnion(archive.deletedPosts ?? [])
    if (removedReposts[archive.query.account]?.count ?? 0) != beforeReposts
      || (deletedPosts[archive.query.account]?.count ?? 0) != beforeDeleted
    {
      bumpAllContentRevisions(account: archive.query.account)
    }
    states[ticket.binding.slotID] = state
    replays.removeValue(forKey: ticket.binding.slotID)
    publishAffected(
      account: archive.query.account, posts: prepared.changedPosts, users: prepared.changedUsers,
      including: [ticket.binding.slotID])
  }

  private static func isFlattenableMediaModule(_ entry: TimelineEntry) -> Bool {
    guard case .module = entry.content,
      entry.purpose == nil,
      entry.moduleTitle == nil,
      entry.connectsPeople == nil
    else { return false }
    return true
  }

  /// Expands pre-flattening cached media-list modules into individual entries on replay so
  /// restored pages match fresh normalization and subsequent `TimelineAddToModule` continuations
  /// neither duplicate posts nor drop earlier items when removing the legacy module ID.
  private static func flattenLegacyMediaModules(
    in state: inout TimelineState, viewport: inout ViewportAnchor?
  ) {
    guard state.entries.contains(where: isFlattenableMediaModule) else { return }
    var seenIDs: Set<String> = []
    var flattened: [TimelineEntry] = []
    var firstChildByModule: [String: String] = [:]
    flattened.reserveCapacity(state.entries.count)
    for entry in state.entries {
      if isFlattenableMediaModule(entry), case .module(let children) = entry.content {
        for child in children where seenIDs.insert(child.id).inserted {
          if firstChildByModule[entry.id.entryID] == nil {
            firstChildByModule[entry.id.entryID] = child.id
          }
          flattened.append(
            TimelineEntry(
              id: EntryIdentity(query: state.query, entryID: child.id),
              sortIndex: entry.sortIndex,
              content: .item(child.content),
              pinned: entry.pinned,
              feedback: child.feedback))
        }
        if let unread = state.unreadEntries.removeValue(forKey: entry.id.entryID) {
          for child in children where state.unreadEntries[child.id] == nil {
            state.unreadEntries[child.id] = unread
          }
        }
        if let gaps = state.windowGaps.removeValue(forKey: entry.id.entryID) {
          for gapID in gaps {
            let target =
              gapID == entry.id.entryID ? (firstChildByModule[entry.id.entryID] ?? gapID) : gapID
            if seenIDs.contains(target) {
              state.windowGaps[target, default: []].insert(target)
            }
          }
        }
      } else if seenIDs.insert(entry.id.entryID).inserted {
        flattened.append(entry)
      }
    }
    state.entries = flattened
    state.unreadEntries = state.unreadEntries.filter { seenIDs.contains($0.key) }
    if let anchor = viewport, let mapped = firstChildByModule[anchor.entryID] {
      viewport = ViewportAnchor(entryID: mapped, offset: 0)
    }
    func remap(_ checkpoint: TimelineWindowCheckpoint) -> TimelineWindowCheckpoint? {
      guard let firstChild = firstChildByModule[checkpoint.entryID] else { return checkpoint }
      if case .module = checkpoint.direction { return nil }
      let target = checkpoint.childID ?? firstChild
      let updated = TimelineWindowCheckpoint(
        direction: checkpoint.direction, cursor: checkpoint.cursor,
        entryID: target, childID: nil)
      return updated.isValid ? updated : nil
    }
    var remappedCheckpoints: [TimelineWindowCheckpoint] = []
    for checkpoint in state.windowCheckpoints {
      if let updated = remap(checkpoint), !remappedCheckpoints.contains(updated) {
        remappedCheckpoints.append(updated)
      }
    }
    state.windowCheckpoints = remappedCheckpoints
    state.earlierWindow = state.earlierWindow.flatMap { remap($0) }.flatMap {
      remappedCheckpoints.contains($0) ? $0 : nil
    }
    state.laterWindow = state.laterWindow.flatMap { remap($0) }.flatMap {
      remappedCheckpoints.contains($0) ? $0 : nil
    }
  }

  public func archive(_ binding: TimelineBinding) throws -> TimelineArchive {
    TimelineArchive(snapshot: try snapshot(binding))
  }

  /// Result of closing a timeline slot when only entry presence and final viewport are needed.
  package struct ClosedViewport: Sendable, Equatable {
    package let hasEntries: Bool
    package let viewport: ViewportAnchor?

    package init(hasEntries: Bool, viewport: ViewportAnchor?) {
      self.hasEntries = hasEntries
      self.viewport = viewport
    }
  }

  public func close(_ binding: TimelineBinding) throws -> TimelineArchive {
    let value = try archive(binding)
    unbind(binding)
    return value
  }

  /// Validates ownership, applies any ordered viewport observation, captures whether the page has
  /// entries and its final viewport anchor, and unbinds the slot without building a full archive.
  package func closeForViewport(
    _ binding: TimelineBinding, viewport: ViewportAnchor? = nil, observation: UInt64? = nil
  ) throws -> ClosedViewport {
    if let observation {
      try setViewport(viewport, binding: binding, observation: observation)
    } else {
      try validate(binding)
    }
    guard let state = states[binding.slotID] else { throw OwnershipError.superseded }
    let closed = ClosedViewport(hasEntries: !state.entries.isEmpty, viewport: state.viewport)
    unbind(binding)
    return closed
  }

  public func unbind(_ binding: TimelineBinding) {
    guard bindings[binding.slotID] == binding else { return }
    references.removeValue(forKey: binding.slotID)
    contentRevisions.removeValue(forKey: binding.slotID)
    cachedProjections.removeValue(forKey: binding.slotID)
    postInteractionDeltas.removeValue(forKey: binding.slotID)
    entities.retain(nil, binding: binding.slotID, account: binding.account.id)
    entities.prune(account: binding.account.id)
    bindings.removeValue(forKey: binding.slotID)
    states.removeValue(forKey: binding.slotID)
    replays.removeValue(forKey: binding.slotID)
    for (id, observer) in observers where observer.binding == binding {
      observer.continuation.finish()
      observers.removeValue(forKey: id)
    }
  }

  public func fail(_ ticket: TimelineLoadTicket, reason: TimelineFailure) {
    guard (try? validate(ticket.binding)) != nil,
      let state = states[ticket.binding.slotID], state.generation == ticket.generation,
      state.loads[ticket.direction] == .loading(ticket.requestID)
    else { return }
    states[ticket.binding.slotID]?.loads[ticket.direction] =
      [.cancelled, .superseded].contains(reason) ? .idle : .failed(reason)
    publish(ticket.binding)
  }

  public func setViewport(
    _ anchor: ViewportAnchor?, binding: TimelineBinding, observation: UInt64? = nil
  ) throws {
    try validate(binding)
    guard var state = states[binding.slotID] else { throw OwnershipError.superseded }
    if let observation {
      guard observation >= state.viewportObservation else { return }
      state.viewportObservation = observation
    }
    if let anchor, !state.entries.contains(where: { $0.id.entryID == anchor.entryID }) { return }
    state.viewport = anchor
    state.effect = .none
    states[binding.slotID] = state
  }

  /// Reading the position does not build the page's entity projections.
  public func viewport(_ binding: TimelineBinding) throws -> ViewportAnchor? {
    try validate(binding)
    guard let state = states[binding.slotID] else { throw OwnershipError.superseded }
    return state.viewport
  }

  public func snapshot(_ binding: TimelineBinding) throws -> TimelineSnapshot {
    try validate(binding)
    guard let state = states[binding.slotID] else { throw OwnershipError.superseded }
    let deleted = deletedPosts[binding.account.id] ?? []
    let contentRevision = contentRevisions[binding.slotID] ?? 0
    let projection: CachedEntityProjection
    if contentRevision != 0,
      let cached = cachedProjections[binding.slotID],
      cached.binding == binding,
      cached.contentRevision == contentRevision
    {
      projection = cached
    } else {
      let referenced = references[binding.slotID] ?? reachable(binding, state: state)
      let rawPosts = entities.posts(account: binding.account.id, ids: referenced.posts)
      let posts =
        deleted.isEmpty
        ? rawPosts
        : rawPosts.mapValues { item in
          deleted.contains(item.post.id) ? item.deleted() : item
        }
      let built = CachedEntityProjection(
        binding: binding, contentRevision: contentRevision, posts: posts,
        users: entities.users(account: binding.account.id, ids: referenced.users),
        relationships: entities.relationships(account: binding.account.id, ids: referenced.users))
      snapshotProjectionBuildCount &+= 1
      if contentRevision != 0, hasFullObserver(for: binding) {
        cachedProjections[binding.slotID] = built
      }
      projection = built
    }
    return TimelineSnapshot(
      binding: binding, state: state, posts: projection.posts,
      users: projection.users, relationships: projection.relationships,
      removedReposts: removedReposts[binding.account.id] ?? [], deletedPosts: deleted,
      deletedLists: deletedLists[binding.account.id] ?? [],
      contentRevision: contentRevision,
      postInteractionDelta: contentRevision == 0 ? nil : postInteractionDeltas[binding.slotID])
  }

  private func lightweightSnapshot(
    _ binding: TimelineBinding, scope: TimelineSnapshotScope
  ) throws -> TimelineSnapshot {
    try validate(binding)
    guard let state = states[binding.slotID] else { throw OwnershipError.superseded }
    var users: [UserIdentity: UserRecord] = [:]
    var relationships: [UserIdentity: UserRelationship] = [:]
    if scope == .ownProfileHeader,
      binding.query.account == binding.account.id,
      state.query.account == binding.account.id
    {
      let ownUser = UserIdentity(
        provider: binding.account.id.provider, userID: binding.account.id.userID)
      let referenced = references[binding.slotID] ?? reachable(binding, state: state)
      if referenced.users.contains(ownUser) {
        if let record = entities.user(account: binding.account.id, id: ownUser) {
          users = [ownUser: record]
        }
        if let relationship = entities.relationship(account: binding.account.id, user: ownUser) {
          relationships = [ownUser: relationship]
        }
      }
    }
    return TimelineSnapshot(
      binding: binding, state: state, posts: [:],
      users: users, relationships: relationships,
      removedReposts: removedReposts[binding.account.id] ?? [],
      deletedPosts: deletedPosts[binding.account.id] ?? [],
      deletedLists: deletedLists[binding.account.id] ?? [],
      contentRevision: contentRevisions[binding.slotID] ?? 0,
      postInteractionDelta: nil)
  }

  public func snapshots(_ binding: TimelineBinding) throws -> AsyncStream<TimelineSnapshot> {
    try snapshots(binding, scope: .full)
  }

  package func snapshots(
    _ binding: TimelineBinding, scope: TimelineSnapshotScope
  ) throws -> AsyncStream<TimelineSnapshot> {
    let initial: TimelineSnapshot
    switch scope {
    case .full:
      initial = try snapshot(binding)
    case .stateOnly, .ownProfileHeader:
      initial = try lightweightSnapshot(binding, scope: scope)
    }
    let id = UUID()
    let pair = AsyncStream<TimelineSnapshot>.makeStream(bufferingPolicy: .bufferingNewest(1))
    observers[id] = Observer(binding: binding, scope: scope, continuation: pair.continuation)
    if scope == .full, initial.contentRevision != 0 {
      cachedProjections[binding.slotID] = CachedEntityProjection(
        binding: binding, contentRevision: initial.contentRevision, posts: initial.posts,
        users: initial.users, relationships: initial.relationships)
    }
    pair.continuation.yield(initial)
    pair.continuation.onTermination = { [weak self] _ in Task { await self?.removeObserver(id) } }
    return pair.stream
  }

  private func hasFullObserver(for binding: TimelineBinding) -> Bool {
    observers.values.contains { $0.binding == binding && $0.scope == .full }
  }

  private func removeObserver(_ id: UUID) {
    guard let removed = observers.removeValue(forKey: id) else { return }
    if removed.scope == .full,
      !hasFullObserver(for: removed.binding),
      cachedProjections[removed.binding.slotID]?.binding == removed.binding
    {
      cachedProjections.removeValue(forKey: removed.binding.slotID)
    }
  }

  private func publish(_ binding: TimelineBinding) {
    var fullSnapshot: TimelineSnapshot?
    var stateOnlySnapshot: TimelineSnapshot?
    var ownProfileHeaderSnapshot: TimelineSnapshot?
    for observer in observers.values where observer.binding == binding {
      let snapshot: TimelineSnapshot
      switch observer.scope {
      case .full:
        if let existing = fullSnapshot {
          snapshot = existing
        } else {
          guard let built = try? self.snapshot(binding) else { return }
          fullSnapshot = built
          snapshot = built
        }
      case .stateOnly:
        if let existing = stateOnlySnapshot {
          snapshot = existing
        } else {
          guard let built = try? self.lightweightSnapshot(binding, scope: .stateOnly) else {
            return
          }
          stateOnlySnapshot = built
          snapshot = built
        }
      case .ownProfileHeader:
        if let existing = ownProfileHeaderSnapshot {
          snapshot = existing
        } else {
          guard let built = try? self.lightweightSnapshot(binding, scope: .ownProfileHeader) else {
            return
          }
          ownProfileHeaderSnapshot = built
          snapshot = built
        }
      }
      observer.continuation.yield(snapshot)
    }
  }
  private func reachable(_ binding: TimelineBinding, state: TimelineState)
    -> TimelineEntityReferences
  {
    TimelineEntityReferences(entries: state.entries) {
      entities.post(account: binding.account.id, id: $0)
    }
  }

  private func nextContentRevision() -> UInt64 {
    contentRevisionCounter &+= 1
    if contentRevisionCounter == 0 { contentRevisionCounter = 1 }
    return contentRevisionCounter
  }

  private func bumpContentRevision(_ slotID: UUID) {
    contentRevisions[slotID] = nextContentRevision()
    cachedProjections.removeValue(forKey: slotID)
    postInteractionDeltas.removeValue(forKey: slotID)
  }

  private func bumpAllContentRevisions(account: AccountID) {
    for (slotID, binding) in bindings where binding.account.id == account {
      bumpContentRevision(slotID)
    }
  }

  private func refreshReferences(_ binding: TimelineBinding) {
    guard let state = states[binding.slotID] else { return }
    bumpContentRevision(binding.slotID)
    let referenced = reachable(binding, state: state)
    references[binding.slotID] = referenced
    entities.retain(referenced, binding: binding.slotID, account: binding.account.id)
  }

  private func publishAffected(
    account: AccountID, posts: Set<PostIdentity> = [], users: Set<UserIdentity> = [],
    including slots: Set<UUID> = []
  ) {
    let affected = bindings.values.filter { binding in
      guard binding.account.id == account else { return false }
      if slots.contains(binding.slotID) { return true }
      guard let referenced = references[binding.slotID] else { return false }
      return !referenced.posts.isDisjoint(with: posts) || !referenced.users.isDisjoint(with: users)
    }
    for binding in affected { refreshReferences(binding) }
    entities.prune(account: account)
    for binding in affected { publish(binding) }
  }

  private func publishNarrowPostInteraction(
    account: AccountID, post: PostIdentity, projection: PostProjection
  ) {
    let affected = bindings.values.filter { binding in
      binding.account.id == account && references[binding.slotID]?.posts.contains(post) == true
    }
    for binding in affected {
      let slotID = binding.slotID
      let previousRevision = contentRevisions[slotID] ?? 0
      let nextRevision = nextContentRevision()
      contentRevisions[slotID] = nextRevision
      if previousRevision != 0, nextRevision != previousRevision {
        postInteractionDeltas[slotID] = TimelinePostInteractionDelta(
          previousContentRevision: previousRevision, post: post)
      } else {
        postInteractionDeltas.removeValue(forKey: slotID)
      }
      if previousRevision != 0,
        let cached = cachedProjections[slotID],
        cached.binding == binding,
        cached.contentRevision == previousRevision,
        hasFullObserver(for: binding)
      {
        var posts = cached.posts
        posts[post] = projection
        cachedProjections[slotID] = CachedEntityProjection(
          binding: binding, contentRevision: nextRevision, posts: posts,
          users: cached.users, relationships: cached.relationships)
      } else {
        cachedProjections.removeValue(forKey: slotID)
      }
    }
    entities.prune(account: account)
    for binding in affected { publish(binding) }
  }

  func retainedEntityCounts(account: AccountID) -> (
    posts: Int, viewers: Int, users: Int, relationships: Int
  ) {
    entities.retainedCounts(account: account)
  }

  public var bindingCount: Int { bindings.count }

  /// Allocates a slotless lookup ticket at request start, capturing the monotonic merge `order`
  /// and observation clock before any remote I/O begins without opening a `TimelineStore` slot.
  public func beginEntityLookup(query: QueryIdentity, account: AccountRef) throws
    -> TimelineLoadTicket
  {
    invalidateRemovedStateIfNeeded(for: account.id)
    guard query.account == account.id,
      !isRetired(account),
      credentialAuthority?.isSessionCurrent(account: account) ?? true,
      account.sessionGeneration >= (accountGenerations[account.id] ?? 0)
    else { throw OwnershipError.superseded }
    synchronizeAccount(account)
    let binding = TimelineBinding(
      slotID: UUID(), identity: UUID(), query: query, account: account)
    let ticket = TimelineLoadTicket(
      binding: binding, requestID: UUID(), startedAt: .now, generation: 1,
      order: try nextOrder(),
      conversationMuteObservation: try observations.begin(account),
      direction: .refresh, cursor: nil, target: nil, windowCheckpoint: nil,
      showLatest: false, replacesWindow: false)
    activeLookups[ticket.requestID] = account.id
    return ticket
  }

  /// Releases an uncommitted slotless entity lookup ticket on failure or cancellation.
  public func cancelEntityLookup(_ ticket: TimelineLoadTicket) {
    activeLookups.removeValue(forKey: ticket.requestID)
  }

  /// Records a higher credential revision observed for `account` so deliveries fetched under
  /// superseded revisions within the same session generation are rejected at commit time.
  public func recordCredentialRevision(_ revision: UInt64, for account: AccountRef) {
    invalidateRemovedStateIfNeeded(for: account.id)
    guard credentialAuthority?.isSessionCurrent(account: account) ?? true,
      accountGenerations[account.id] == account.sessionGeneration
    else { return }
    credentialRevisions[account.id] = max(credentialRevisions[account.id] ?? 0, revision)
  }

  /// Outcome of a zero-slot entity lookup commit: authoritative merged user records, post-merge
  /// relationships, per-field winning request-start orders, and the monotonic `EntityStore`
  /// revision (`archiveRevision`) so offline profile archives always reflect the latest merged view.
  public struct EntityLookupCommit: Sendable {
    public let users: [UserRecord]
    public let relationships: [UserIdentity: UserRelationship]
    public let relationshipFieldOrders: [UserIdentity: [RelationshipField: UInt64]]
    public let order: UInt64
    public let archiveRevision: UInt64
  }

  /// Commits entities returned by a single-entity lookup without allocating a `TimelineStore`
  /// page slot. Enforces ticket liveness, account generation, credential revision, and request
  /// lease ownership, and merges using the request-start `ticket.order` so delayed responses
  /// cannot overwrite newer user or relationship fields or resurrect a removed account.
  @discardableResult
  public func commitEntityLookup(
    _ delta: EntityDelta, ticket: TimelineLoadTicket, lease: RequestLease,
    observation: RequestObservation? = nil
  ) throws -> EntityLookupCommit {
    try Task.checkCancellation()
    let account = ticket.binding.account
    invalidateRemovedStateIfNeeded(for: account.id)
    guard activeLookups.removeValue(forKey: ticket.requestID) == account.id,
      accountGenerations[account.id] == account.sessionGeneration,
      lease.credential.account == account,
      lease.queryGeneration == ticket.generation,
      lease.credential.revision >= (credentialRevisions[account.id] ?? 0),
      credentialAuthority?.isCurrent(account: account, revision: lease.credential.revision) ?? true
    else { throw OwnershipError.superseded }
    credentialRevisions[account.id] = max(
      credentialRevisions[account.id] ?? 0, lease.credential.revision)
    let prepared = try entities.prepare(
      delta, account: account.id, order: ticket.order,
      muteObservation: observation ?? ticket.conversationMuteObservation,
      protecting: deletedPosts[account.id] ?? [])
    entities.commit(prepared)
    publishAffected(account: account.id, posts: prepared.changedPosts, users: prepared.changedUsers)
    let users = delta.users.compactMap { entities.user(account: account.id, id: $0.id) }
    var mergedRelationships: [UserIdentity: UserRelationship] = [:]
    var mergedFieldOrders: [UserIdentity: [RelationshipField: UInt64]] = [:]
    for patch in delta.relationships where patch.account == account.id {
      if let effective = entities.relationship(account: account.id, user: patch.user) {
        mergedRelationships[patch.user] = effective
        mergedFieldOrders[patch.user] = entities.relationshipFieldOrders(
          account: account.id, user: patch.user)
      }
    }
    return EntityLookupCommit(
      users: users, relationships: mergedRelationships,
      relationshipFieldOrders: mergedFieldOrders, order: ticket.order,
      archiveRevision: entities.currentRevision)
  }

  /// Confirmed own-profile values supersede already-running reads for this account.
  public func applyOwnProfile(_ patch: UserPatch, account: AccountRef) throws -> UserRecord {
    try validateSession(account)
    guard patch.id.userID == account.id.userID else { throw OwnershipError.superseded }
    var delta = EntityDelta()
    delta.users = [patch]
    let prepared = try entities.apply(delta, account: account.id, order: nextOrder())
    guard let user = entities.user(account: account.id, id: patch.id) else {
      throw OwnershipError.superseded
    }
    publishAffected(account: account.id, posts: prepared.changedPosts, users: prepared.changedUsers)
    return user
  }

  /// An acknowledged creation can populate detail immediately, without claiming a remote
  /// timeline read. Confirmed deletions and account/session ownership still take precedence.
  public func seedCreatedPost(_ post: PostIdentity, entities delta: EntityDelta, owner: AccountRef)
    throws
  {
    try validateSession(owner)
    guard
      delta.posts.contains(where: {
        $0.id == post && $0.author == .value(UserIdentity(userID: owner.id.userID))
      })
    else { throw OwnershipError.superseded }
    let prepared = try entities.prepare(
      delta, account: owner.id, order: nextOrder(), protecting: deletedPosts[owner.id] ?? [])
    entities.commit(prepared)
    publishAffected(account: owner.id, posts: prepared.changedPosts, users: prepared.changedUsers)
  }

  /// Installs the same relationship fact in every open surface for this viewing account.
  /// The HTTP observation, rather than the caller's installation time, orders each field.
  public func applyProfileRelationship(
    _ value: ProfileRelationship, observation: RequestObservation?, account: AccountRef
  ) throws {
    try validateSession(account)
    guard value.source.userID == account.id.userID, value.target.provider == account.id.provider,
      observation?.owner == account
    else { throw OwnershipError.superseded }
    var fields: [RelationshipField: FieldInput<Bool>] = [:]
    if let following = value.following { fields[.following] = .value(following) }
    if let retweets = value.wantRetweets { fields[.wantsReposts] = .value(retweets) }
    var delta = EntityDelta()
    delta.relationships = [
      RelationshipPatch(account: account.id, user: value.target, fetchedAt: Date(), fields: fields)
    ]
    let prepared = try entities.apply(
      delta, account: account.id, order: nextOrder(), observation: observation)
    publishAffected(account: account.id, posts: prepared.changedPosts, users: prepared.changedUsers)
  }

  /// A confirmed mute, unmute, block, or unblock: one relationship field changes in every open
  /// surface for this viewing account. Returns the relationship as the store now holds it.
  public func applyRelationship(
    _ field: RelationshipField, value: Bool, user: UserIdentity, account: AccountRef
  ) throws -> UserRelationship {
    try validateSession(account)
    var delta = EntityDelta()
    delta.relationships = [
      RelationshipPatch(
        account: account.id, user: user, fetchedAt: Date(), fields: [field: .value(value)])
    ]
    let prepared = try entities.apply(
      delta, account: account.id, order: nextOrder(), observation: observations.begin(account))
    publishAffected(account: account.id, posts: prepared.changedPosts, users: prepared.changedUsers)
    var result =
      entities.relationship(account: account.id, user: user)
      ?? UserRelationship(account: account.id, user: user)
    result.fields[field] = value
    return result
  }

  /// A confirmed follow or unfollow: the account's relationship to the user, and the user's
  /// follower count moved by `followerChange` only from a count the server stated.
  public func applyFollow(
    _ following: Bool, user: UserIdentity, followerChange: Int, account: AccountRef
  ) throws {
    try validateSession(account)
    let now = Date()
    var delta = EntityDelta()
    delta.relationships = [
      RelationshipPatch(
        account: account.id, user: user, fetchedAt: now, fields: [.following: .value(following)])
    ]
    if followerChange != 0,
      let current = entities.user(account: account.id, id: user)?.followers
    {
      var patch = UserPatch(id: user, fetchedAt: now)
      patch.followers = .value(max(0, current + followerChange))
      delta.users = [patch]
    }
    let prepared = try entities.apply(
      delta, account: account.id, order: nextOrder(), observation: observations.begin(account))
    publishAffected(account: account.id, posts: prepared.changedPosts, users: prepared.changedUsers)
  }

  /// A confirmed interaction updates the account's shared post, so every page that shows it
  /// changes together. The count moves only by the confirmed change and only from a count the
  /// server stated; an unknown count stays unknown.
  public func confirmPostInteraction(
    _ action: PostAction, value: Bool, outcome: MutationOutcome, post: PostIdentity,
    account: AccountRef
  ) throws -> (ConfirmedPostInteraction?, ConfirmedRepostRemoval?) {
    try validateSession(account)
    let previous = entities.projection(account: account.id, id: post)?.viewer.fields[action.field]
    let change = outcome == .applied && previous == !value ? (value ? 1 : -1) : 0
    let (projection, removal) = try updatePostInteraction(
      action.field, value: value, count: action.count, change: change, post: post, account: account)
    let confirmation = projection.map {
      ConfirmedPostInteraction(action: action, projection: $0)
    }
    return (confirmation, removal)
  }

  private func updatePostInteraction(
    _ field: PostViewerField, value: Bool, count: PostCount, change: Int, post: PostIdentity,
    account: AccountRef
  ) throws -> (PostProjection?, ConfirmedRepostRemoval?) {
    try validateSession(account)
    var delta = EntityDelta()
    delta.postViewers = [
      PostViewerPatch(account: account.id, post: post, fields: [field: .value(value)])
    ]
    if change != 0, let current = entities.post(account: account.id, id: post)?.counts[count] {
      var patch = PostPatch(id: post)
      patch.counts[count] = .value(max(0, current + change))
      delta.posts = [patch]
    }
    let prepared = try entities.apply(delta, account: account.id, order: nextOrder())
    let projection = entities.projection(account: account.id, id: post)
    var removal: ConfirmedRepostRemoval?
    if field == .reposted, !value {
      var confirmed = ConfirmedRepostRemoval(
        original: post, outerPosts: [],
        repostCount: entities.post(account: account.id, id: post)?.counts[.reposts])
      confirmed.version = projection?.version
      for id in entities.reposts(account: account.id, original: post)
      where id != post
        && entities.post(account: account.id, id: id)?.author
          == UserIdentity(provider: account.id.provider, userID: account.id.userID)
      {
        confirmed.outerPosts.insert(id)
      }
      for state in states.values where state.query.account == account.id {
        for entry in state.entries {
          let items: [TimelineItemContent]
          switch entry.content {
          case .item(let item): items = [item]
          case .module(let children): items = children.map(\.content)
          }
          confirmed.outerPosts.formUnion(
            items.compactMap { confirmed.matchingOuterPost($0, account: account.id) })
        }
      }
      let beforeReposts = removedReposts[account.id]?.count ?? 0
      removedReposts[account.id, default: []].formUnion(confirmed.outerPosts)
      if (removedReposts[account.id]?.count ?? 0) != beforeReposts {
        bumpAllContentRevisions(account: account.id)
      }
      removal = confirmed
    }
    if field == .liked || field == .bookmarked,
      removal == nil,
      prepared.changedPosts == [post],
      prepared.changedUsers.isEmpty,
      !(deletedPosts[account.id]?.contains(post) ?? false),
      let projection
    {
      publishNarrowPostInteraction(account: account.id, post: post, projection: projection)
    } else {
      publishAffected(
        account: account.id, posts: prepared.changedPosts.union(removal?.outerPosts ?? []),
        users: prepared.changedUsers)
    }
    return (projection, removal)
  }

  /// Includes identities found in previously closed saved pages, after an ownership check.
  public func retireReposts(_ posts: Set<PostIdentity>, account: AccountRef) throws {
    try validateSession(account)
    let beforeReposts = removedReposts[account.id]?.count ?? 0
    removedReposts[account.id, default: []].formUnion(posts)
    if (removedReposts[account.id]?.count ?? 0) != beforeReposts {
      bumpAllContentRevisions(account: account.id)
    }
    publishAffected(account: account.id, posts: posts)
  }

  /// Applies the confirmed server card without incrementing any locally inferred count.
  public func applyPollVote(_ poll: PostPoll, post: PostIdentity, account: AccountRef) throws {
    try validateSession(account)
    guard let card = entities.post(account: account.id, id: post)?.card,
      card.poll?.id == poll.id, poll.selectedChoiceID != nil
    else { throw PollVoteError.unconfirmed }
    var patch = PostPatch(id: post)
    patch.card = .value(card.replacingPoll(poll))
    var delta = EntityDelta()
    delta.posts = [patch]
    let prepared = try entities.apply(delta, account: account.id, order: nextOrder())
    publishAffected(account: account.id, posts: prepared.changedPosts, users: prepared.changedUsers)
  }

  /// The username of the post's author as the account last read it, for the post's address.
  public func authorUsername(of post: PostIdentity, account: AccountID) -> String? {
    guard let author = entities.post(account: account, id: post)?.author else { return nil }
    return entities.user(account: account, id: author)?.username
  }

  public func mediaProjection(_ post: PostIdentity, owner: AccountRef) throws -> PostProjection? {
    try validateSession(owner)
    return entities.projection(account: owner.id, id: post)
  }

  public func effectiveRestrictions(
    appearance: PostAppearance, owner: AccountRef, use: PostRestrictionUse = .reading
  ) throws
    -> EffectivePostRestrictions
  {
    try validateSession(owner)
    guard appearance.post.provider == owner.id.provider,
      appearance.occurrence == nil || appearance.occurrence?.entry.query.account == owner.id
    else { throw OwnershipError.superseded }
    return RoostDomain.effectiveRestrictions(
      appearance: appearance, projection: { entities.projection(account: owner.id, id: $0) },
      position: { occurrence in
        states.values.lazy.filter { $0.query == occurrence.entry.query }
          .compactMap { appearanceItem(occurrence, entries: $0.entries) }.first
      }, use: use)
  }

  /// A feedback placeholder retains the original entry in the timeline. If a page update
  /// removed it, undo can reinsert it beside its original anchors, only in the same generation.
  public func restoreFeedbackEntry(
    _ entry: TimelineEntry, binding: TimelineBinding, generation: UInt64,
    previous: String?, next: String?, childID: String? = nil
  ) throws -> Bool {
    try validate(binding)
    guard var state = states[binding.slotID], state.generation == generation else { return false }
    guard entry.id.query == binding.query else { return false }
    if let existing = state.entries.firstIndex(where: { $0.id == entry.id }) {
      guard let childID else { return state.entries[existing].content == entry.content }
      guard case .module(let original) = entry.content,
        let childIndex = original.firstIndex(where: { $0.id == childID }),
        case .module(var current) = state.entries[existing].content
      else { return false }
      let child = original[childIndex]
      if let found = current.first(where: { $0.id == childID }) { return found == child }
      let nextChild = original.dropFirst(childIndex + 1).first { anchor in
        current.contains { $0.id == anchor.id }
      }
      let previousChild = original.prefix(childIndex).last { anchor in
        current.contains { $0.id == anchor.id }
      }
      let at =
        nextChild.flatMap { anchor in current.firstIndex { $0.id == anchor.id } }
        ?? previousChild.flatMap { anchor in
          current.firstIndex { $0.id == anchor.id }.map { $0 + 1 }
        }
        ?? 0
      current.insert(child, at: at)
      state.entries[existing].content = .module(current)
      state.revision += 1
      states[binding.slotID] = state
      refreshReferences(binding)
      publish(binding)
      return true
    }
    let index =
      next.flatMap { next in state.entries.firstIndex { $0.id.entryID == next } }
      ?? previous.flatMap { previous in
        state.entries.firstIndex { $0.id.entryID == previous }.map { $0 + 1 }
      }
      ?? 0
    state.entries.insert(entry, at: index)
    state.revision += 1
    states[binding.slotID] = state
    refreshReferences(binding)
    publish(binding)
    return true
  }

  /// A deletion request must belong to the current account and a loaded own post. A prior
  /// confirmed deletion is idempotent even though its tombstone no longer carries an author.
  public func validatePostDeletion(_ post: PostIdentity, account: AccountRef) throws -> Bool {
    try validateSession(account)
    if deletedPosts[account.id]?.contains(post) == true { return true }
    guard post.provider == account.id.provider,
      entities.post(account: account.id, id: post)?.author
        == UserIdentity(provider: account.id.provider, userID: account.id.userID)
    else { throw PostDeletionError.notOwned }
    return false
  }

  /// Confirmed deletion cannot be revived by later reads or older cache replay. Every page,
  /// including quotes and other actors' reposts, keeps a tombstone for the original identity.
  public func applyPostDeletion(_ post: PostIdentity, account: AccountRef) throws {
    try validateSession(account)
    guard post.provider == account.id.provider, !post.postID.isEmpty else {
      throw PostDeletionError.notOwned
    }
    var delta = EntityDelta()
    delta.postViewers = [
      PostViewerPatch(
        account: account.id, post: post, fields: [:], visibility: .value(.unavailable("deleted")))
    ]
    let prepared = try entities.prepare(
      delta, account: account.id, order: nextOrder(), deleting: [post])
    entities.commit(prepared)
    if deletedPosts[account.id, default: []].insert(post).inserted {
      bumpAllContentRevisions(account: account.id)
    }
    publishAffected(
      account: account.id, posts: prepared.changedPosts.union([post]), users: prepared.changedUsers)
  }

  /// Removes `account` ONLY IF it is not currently active in `credentialAuthority`, checked
  /// atomically on this actor so a delayed removal notification suspended across actor hops never
  /// unbinds a newly re-logged-in session.
  public func removeAccountIfNotActive(_ account: AccountID) {
    if let authority = credentialAuthority, authority.hasActiveAccount(account) {
      return
    }
    removeAccount(account)
  }

  public func removeAccount(_ account: AccountID) {
    if let removed = accountGenerations.removeValue(forKey: account) {
      retiredGenerations[account] = max(retiredGenerations[account] ?? 0, removed)
    }
    activeLookups = activeLookups.filter { $0.value != account }
    credentialRevisions.removeValue(forKey: account)
    for binding in bindings.values where binding.account.id == account { unbind(binding) }
    cachedProjections = cachedProjections.filter { $0.value.binding.account.id != account }
    entities.remove(account: account)
    removedReposts.removeValue(forKey: account)
    deletedPosts.removeValue(forKey: account)
    deletedLists.removeValue(forKey: account)
    changedLists.removeValue(forKey: account)
  }

  public func applyListSummary(_ list: ListSummary, account: AccountRef) throws {
    try validateSession(account)
    guard !list.id.isEmpty, list.ownerID == account.id.userID,
      !(deletedLists[account.id] ?? []).contains(list.id)
    else { throw ListManagementError.notOwner }
    changedLists[account.id, default: [:]][list.id] = (list, .now)
    projectAllLists(account: account.id)
  }

  public func applyListDeletion(_ list: String, account: AccountRef) throws {
    try validateSession(account)
    guard !list.isEmpty, list.utf8.count <= 1024 else { throw ListManagementError.rejected }
    deletedLists[account.id, default: []].insert(list)
    changedLists[account.id]?.removeValue(forKey: list)
    projectAllLists(account: account.id)
  }

  private func projectAllLists(account: AccountID) {
    var changed: Set<UUID> = []
    for (slot, var state) in states where state.query.account == account {
      let old = state
      projectLists(&state, account: account, readStartedAt: nil)
      if state != old {
        states[slot] = state
        changed.insert(slot)
      }
    }
    publishAffected(account: account, including: changed)
  }

  private func projectLists(
    _ state: inout TimelineState, account: AccountID,
    readStartedAt: ContinuousClock.Instant?, additionalDeletions: Set<String> = []
  ) {
    let removed = (deletedLists[account] ?? []).union(additionalDeletions)
    let updates = (changedLists[account] ?? [:]).filter { pair in
      readStartedAt.map({ $0 < pair.value.at }) ?? true
    }.mapValues(\.list)
    if [TimelineKind.list, .listMembers].contains(state.query.timeline),
      state.query.owner.map({ removed.contains($0) }) == true
    {
      state.entries = []
      state.cursors = [:]
      state.loads[.append] = .exhausted
      state.loads[.prepend] = .exhausted
    } else {
      state.entries = ListTimelineProjection.entries(
        state.entries, deleted: removed, updated: updates)
    }
    let kept = Set(state.entries.map { $0.id.entryID })
    state.unreadEntries = state.unreadEntries.filter { kept.contains($0.key) }
    state.viewport = state.viewport.flatMap { kept.contains($0.entryID) ? $0 : nil }
  }

  public func relationship(account: AccountID, user: UserIdentity) -> UserRelationship? {
    entities.relationship(account: account, user: user)
  }
}
