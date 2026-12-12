public import Foundation
public import RoostDomain
public import RoostIdentity
public import RoostPersistence
import RoostPlatform

public enum InteractionReadError: Error, Sendable { case unstated }

public enum TimelineCacheState: Sendable, Equatable {
  case missing, fresh, stale, failed
  /// Entities or a snapshot without a read timestamp do not prove a saved page of this query.
  case entityOnly
}

/// Saving a successful read may fail independently of its network and normalization result.
public nonisolated enum TimelineCacheSaveResult: Sendable, Equatable {
  case saved, oversized, failed
}

public actor TimelineReader: MentionSuggesting, TimelineExecutionRefreshing, UserRelationshipReading
{
  private struct PendingClose {
    let id: UUID
    let task: Task<Void, Never>
  }
  private let store: TimelineStore
  private let cache: TimelineFileCache
  private let source: any TimelineDataSource
  private let permissionSource: (any TimelineDataSource)?
  private var closingTasks: [QueryIdentity: PendingClose] = [:]
  public init(
    store: TimelineStore, cache: TimelineFileCache, source: any TimelineDataSource,
    permissionSource: (any TimelineDataSource)? = nil
  ) {
    self.store = store
    self.cache = cache
    self.source = source
    self.permissionSource = permissionSource
  }
  /// Deletes cached snapshots of accounts that are no longer on this device.
  public func retainAccounts(_ accounts: Set<AccountID>) async throws {
    try await cache.retainAccounts(accounts)
  }
  public func synchronizeAccount(_ account: AccountRef) async {
    await store.synchronizeAccount(account)
    await cache.synchronizeAccount(account)
  }
  public func open(slotID: UUID, query: QueryIdentity, account: AccountRef) async throws
    -> TimelineBinding
  {
    try Task.checkCancellation()
    return try await store.bind(slotID: slotID, query: query, account: account)
  }
  public func snapshots(_ binding: TimelineBinding) async throws -> AsyncStream<TimelineSnapshot> {
    try await store.snapshots(binding)
  }
  package func snapshots(
    _ binding: TimelineBinding, scope: TimelineSnapshotScope
  ) async throws -> AsyncStream<TimelineSnapshot> {
    try await store.snapshots(binding, scope: scope)
  }
  public func snapshot(_ binding: TimelineBinding) async throws -> TimelineSnapshot {
    try await store.snapshot(binding)
  }
  public func confirmList(_ list: ListSummary, owner: AccountRef) async throws {
    try await store.applyListSummary(list, account: owner)
    try await cache.saveListSummary(list, owner: owner)
  }
  public func confirmListDeletion(_ list: String, owner: AccountRef) async throws {
    try await store.applyListDeletion(list, account: owner)
    try await cache.saveListDeletion(list, owner: owner)
  }
  public func invalidatePostManagement(
    _ post: PostIdentity, owner: AccountRef, profileChanged: Bool
  ) async throws {
    try await cache.invalidatePostManagement(post, owner: owner, profileChanged: profileChanged)
  }
  /// Account panels use only a saved profile. This never starts a remote lookup.
  public func cachedProfile(owner: AccountRef) async throws -> UserRecord? {
    let query = QueryIdentity(account: owner.id, timeline: .user, owner: owner.id.userID)
    if case .hit(let archive, _) = try await cache.read(query: query, owner: owner) {
      return archive.users.first { $0.id.userID == owner.id.userID }
    }
    return nil
  }
  public func mentionSuggestions(prefix: String, owner: AccountRef) async throws
    -> [MentionCandidate]
  {
    try await cache.mentionSuggestions(prefix: prefix, owner: owner)
  }
  /// Only a Boolean stated by this response can authorize retrying an interaction.
  public func postInteractionState(_ target: PostInteractionTarget) async throws -> Bool {
    let binding = try await open(
      slotID: UUID(),
      query: QueryIdentity(account: target.owner.id, timeline: .post, owner: target.post.postID),
      account: target.owner)
    do {
      let batch = try await fetchAndCommit(.refresh, binding: binding)
      let values = Set(
        batch.entities.postViewers.compactMap { patch -> Bool? in
          guard patch.account == target.owner.id, patch.post == target.post,
            let field = patch.fields[target.action.field], case .value(let value) = field
          else { return nil }
          return value
        })
      guard values.count == 1, let value = values.first else { throw InteractionReadError.unstated }
      await discard(binding)
      return value
    } catch {
      await discard(binding)
      throw error
    }
  }
  /// Fresh read-only check of a post's poll card, used to reconcile uncertain votes without replay.
  public func pollState(post: PostIdentity, owner: AccountRef) async throws -> PostPoll? {
    let binding = try await open(
      slotID: UUID(),
      query: QueryIdentity(account: owner.id, timeline: .post, owner: post.postID),
      account: owner)
    do {
      let batch = try await fetchAndCommit(.refresh, binding: binding)
      await discard(binding)
      if let patch = batch.entities.posts.first(where: { $0.id == post }),
        case .value(let card) = patch.card, card.kind == .poll
      {
        return card.poll
      }
      return nil
    } catch {
      await discard(binding)
      throw error
    }
  }
  /// Fresh read-only lookup of the account's own lists directory to locate an uncertain creation.
  public func ownedLists(owner: AccountRef) async throws -> [ListSummary] {
    let binding = try await open(
      slotID: UUID(),
      query: QueryIdentity(account: owner.id, timeline: .lists, owner: owner.id.userID),
      account: owner)
    do {
      let batch = try await fetchAndCommit(.refresh, binding: binding)
      _ = try? await save(binding)
      await close(binding)
      var results: [ListSummary] = []
      var seen: Set<String> = []
      for instruction in batch.patch.instructions {
        let entries: [TimelineEntry]
        switch instruction {
        case .add(let values): entries = values
        case .replace(_, let value), .pin(let value): entries = [value]
        case .addToModule(_, let children, _):
          for child in children {
            if case .list(let summary) = child.content, summary.ownerID == owner.id.userID,
              seen.insert(summary.id).inserted
            {
              results.append(summary)
            }
          }
          continue
        default: continue
        }
        for entry in entries {
          let items: [TimelineItemContent] =
            switch entry.content {
            case .item(let item): [item]
            case .module(let children): children.map(\.content)
            }
          for item in items {
            if case .list(let summary) = item, summary.ownerID == owner.id.userID,
              seen.insert(summary.id).inserted
            {
              results.append(summary)
            }
          }
        }
      }
      return results
    } catch {
      await close(binding)
      throw error
    }
  }
  /// Executes a single-entity lookup directly against the data source without allocating a
  /// `TimelineStore` page slot.
  public func lookup(_ target: EntityLookup, owner: AccountRef) async throws -> EntityDelta {
    try await DataSourceEntityLookup(dataSource: source).lookup(target, owner: owner)
  }

  /// One fresh user lookup, isolated from profile-post pagination and checked before commit.
  /// Runs directly without allocating a `TimelineStore` slot: allocates a request-start order
  /// ticket and cache write ticket before network I/O, supports optional `notBefore` freshness
  /// floors for post-write confirmation, holds the request lease across both memory commit and
  /// bounded profile/relationship persistence, re-validates lease/credential revision at both
  /// boundaries, propagates cancellation cleanly, and orders both memory and disk relationship
  /// fields by request-start order.
  public func relationship(user: UserIdentity, owner: AccountRef) async throws -> UserActionResult {
    try await relationship(user: user, owner: owner, notBefore: nil)
  }

  /// The in-memory relationship changes at once; the saved copy catches up on the next read.
  public func confirm(
    _ field: RelationshipField, value: Bool, user: UserIdentity, owner: AccountRef
  ) async throws -> UserActionResult {
    let relationship = try await store.applyRelationship(
      field, value: value, user: user, account: owner)
    return UserActionResult(relationship: relationship, cacheSaved: true)
  }

  public func relationship(
    user: UserIdentity, owner: AccountRef, notBefore: ContinuousClock.Instant?
  ) async throws -> UserActionResult {
    let query = EntityLookup.userByID(user).queryIdentity(account: owner.id)
    var ticket = try await store.beginEntityLookup(query: query, account: owner)
    ticket.readNotBefore = notBefore
    let cacheTicket: TimelineCacheWrite
    do {
      cacheTicket = try await cache.prepareEntityWrite(query: query, owner: owner)
    } catch {
      await store.cancelEntityLookup(ticket)
      throw error
    }
    let delivery: TimelineReadDelivery
    do {
      delivery = try await source.fetch(ticket)
    } catch {
      await store.cancelEntityLookup(ticket)
      await cache.cancelEntityWrite(cacheTicket)
      throw error
    }
    do {
      try Task.checkCancellation()
      try await source.validate(delivery.lease)
      guard delivery.batch.patch.query == query else { throw TimelineError.wrongQuery }
      let committed = try await store.commitEntityLookup(
        delivery.batch.entities, ticket: ticket, lease: delivery.lease,
        observation: delivery.batch.requestObservation)
      guard
        let patch = delivery.batch.entities.relationships.first(where: {
          $0.account == owner.id && $0.user == user
        })
      else { throw UserActionError.unconfirmed }
      // Shared fields can predate this response. Only fields carried by this read can confirm
      // a preflight or mutation; missing and null values never inherit a cached Boolean.
      var responseValue = UserRelationship(account: owner.id, user: user)
      responseValue.fetchedAt = patch.fetchedAt
      for (field, input) in patch.fields {
        if case .value(let flag) = input { responseValue.fields[field] = flag }
      }
      // For disk persistence, use the post-merge authoritative fields (ordered by request-start
      // ticket.order in both EntityStore and TimelineFileCache) and re-validate the lease right
      // before disk write so mid-flight credential rotation or cancellation never commits stale data.
      try Task.checkCancellation()
      try await source.validate(delivery.lease)
      let durableValue = committed.relationships[user] ?? responseValue
      let profileArchive =
        committed.users.isEmpty
        ? nil
        : TimelineArchive(
          query: query, users: committed.users, relationships: [durableValue],
          fetchedAt: delivery.receivedAt
        )
      var durable = true
      do {
        durable = try await cache.saveEntityLookup(
          relationship: durableValue, profileArchive: profileArchive, ticket: cacheTicket,
          order: committed.order, fieldOrders: committed.relationshipFieldOrders[user] ?? [:],
          archiveRevision: committed.archiveRevision,
          credentialRevision: delivery.lease.credential.revision, now: delivery.receivedAt)
      } catch is CancellationError {
        throw CancellationError()
      } catch TimelineCacheError.superseded {
        throw OwnershipError.superseded
      } catch {
        durable = false
      }
      await source.release(delivery.lease)
      return UserActionResult(relationship: responseValue, cacheSaved: durable)
    } catch {
      await source.release(delivery.lease)
      await store.cancelEntityLookup(ticket)
      await cache.cancelEntityWrite(cacheTicket)
      throw error
    }
  }
  #if DEBUG
    /// Recovery requires this response to identify one visible owner; cached entities are not proof.
    public func confirmRecoveryProfile(owner: AccountRef) async throws -> Bool {
      let lookup = DataSourceEntityLookup(dataSource: source)
      let entities = try await lookup.lookup(
        .userByID(UserIdentity(userID: owner.id.userID)), owner: owner)
      let users = entities.users
      return users.count == 1
        && users[0].id == UserIdentity(userID: owner.id.userID)
        && users[0].visibility == .value(.visible)
    }
  #endif
  public func restore(_ binding: TimelineBinding) async throws -> TimelineCacheState {
    if let pending = closingTasks[binding.query]?.task {
      await pending.value
      try Task.checkCancellation()
    }
    let ticket = try await store.beginReplay(binding)
    let result = try await cache.read(query: binding.query, owner: binding.account)
    try Task.checkCancellation()
    switch result {
    case .hit(let archive, let freshness):
      try await store.replay(archive, ticket: ticket)
      if archive.fetchedAt == nil { return .entityOnly }
      return freshness == .fresh ? .fresh : .stale
    case .miss(let reason):
      if try await store.seedEntityPage(binding) { return .entityOnly }
      // An unreadable account journal must not be bypassed by another saved page. Keep
      // offline recovery closed while allowing the caller to perform a fresh server read.
      if reason == .unreadable { return .failed }
      if let archive = try await cache.entityArchive(query: binding.query, owner: binding.account),
        try await store.seedEntityPage(binding, archive: archive)
      {
        return .entityOnly
      }
      return reason == .absent ? .missing : .failed
    }
  }
  /// Returns whether the successful response could also be saved for offline use.
  public func load(_ direction: LoadDirection, binding: TimelineBinding) async throws -> Bool {
    try await loadWithCacheResult(direction, binding: binding) == .saved
  }
  /// Execution-time capability reads must not join a request that predates this check.
  public func refreshForExecution(_ binding: TimelineBinding) async throws {
    let notBefore = ContinuousClock.now
    var ticket = try await store.begin(.refresh, binding: binding)
    ticket.readNotBefore = notBefore
    _ = try await fetchAndCommit(ticket, showLatest: false)
  }
  /// A new focal read uses the ordinary account/credential lease and normalized store commit.
  /// A quoted body or another media identity cannot authorize the requested video.
  public func readDownloadPermission(
    post: PostIdentity, media: MediaIdentity, owner: AccountRef
  ) async throws {
    let notBefore = ContinuousClock.now
    let binding = try await open(
      slotID: UUID(),
      query: QueryIdentity(account: owner.id, timeline: .post, owner: post.postID), account: owner)
    do {
      var ticket = try await store.begin(.refresh, binding: binding)
      ticket.readNotBefore = notBefore
      _ = try await fetchAndCommit(ticket, showLatest: false, source: permissionSource) { batch in
        let direct = batch.patch.instructions.contains { instruction in
          let entries: [TimelineEntry]
          switch instruction {
          case .add(let values): entries = values
          case .replace(_, let value): entries = [value]
          default: return false
          }
          return entries.contains { entry in
            let items: [TimelineItemContent]
            switch entry.content {
            case .item(let item): items = [item]
            case .module(let children): items = children.map(\.content)
            }
            return items.contains { item in
              guard case .post(.present(let identity), let repost) = item else { return false }
              return identity == post && repost == nil
            }
          }
        }
        guard direct,
          batch.entities.posts.contains(where: { patch in
            guard patch.id == post else { return false }
            if case .value(let items) = patch.media,
              items.contains(where: { $0.id == media && $0.downloadPermissionIsComplete == true })
            {
              return true
            }
            if case .value(let article) = patch.articlePreview,
              article.body?.media.contains(where: {
                $0.id == media && $0.downloadPermissionIsComplete == true
              }) == true
            {
              return true
            }
            return false
          })
        else { throw MediaDownloadPermissionError.readFailed }
      }
      await discard(binding)
    } catch {
      await discard(binding)
      throw error
    }
  }
  /// A fresh focal response may complete a partial entity's visibility. Identity is checked
  /// before committing; missing fields keep their known values through the ordinary merge.
  public func readVisibility(post: PostIdentity, owner: AccountRef) async throws {
    let notBefore = ContinuousClock.now
    let binding = try await open(
      slotID: UUID(),
      query: QueryIdentity(account: owner.id, timeline: .post, owner: post.postID), account: owner)
    do {
      var ticket = try await store.begin(.refresh, binding: binding)
      ticket.readNotBefore = notBefore
      _ = try await fetchAndCommit(ticket, showLatest: false, source: permissionSource) { batch in
        let direct = batch.patch.instructions.contains { instruction in
          let entries: [TimelineEntry]
          switch instruction {
          case .add(let values): entries = values
          case .replace(_, let value): entries = [value]
          default: return false
          }
          return entries.contains { entry in
            let items: [TimelineItemContent]
            switch entry.content {
            case .item(let item): items = [item]
            case .module(let children): items = children.map(\.content)
            }
            return items.contains {
              guard case .post(let reference, let repost) = $0 else { return false }
              return (repost?.outerPost ?? reference.identity) == post
            }
          }
        }
        guard direct else { throw PostVisibilityReadError.readFailed }
      }
      await discard(binding)
    } catch {
      await discard(binding)
      throw error
    }
  }
  public func loadWithCacheResult(
    _ direction: LoadDirection, binding: TimelineBinding, showLatest: Bool = false,
    notBefore: ContinuousClock.Instant? = nil
  )
    async throws -> TimelineCacheSaveResult
  {
    var ticket = try await store.begin(direction, binding: binding)
    ticket.readNotBefore = notBefore
    _ = try await fetchAndCommit(ticket, showLatest: showLatest)
    return try await saveResult(binding)
  }

  private func fetchAndCommit(
    _ direction: LoadDirection, binding: TimelineBinding, showLatest: Bool = false
  )
    async throws -> NormalizedBatch
  {
    let ticket = try await store.begin(direction, binding: binding)
    return try await fetchAndCommit(ticket, showLatest: showLatest)
  }

  public func loadWindow(_ binding: TimelineBinding, later: Bool = false) async throws
    -> TimelineCacheSaveResult
  {
    let ticket = try await store.beginWindow(binding, later: later)
    _ = try await fetchAndCommit(ticket, showLatest: false)
    return try await saveResult(binding)
  }

  private func fetchAndCommit(
    _ ticket: TimelineLoadTicket, showLatest: Bool,
    source override: (any TimelineDataSource)? = nil,
    validateBatch: @Sendable (NormalizedBatch) throws -> Void = { _ in }
  ) async throws
    -> NormalizedBatch
  {
    let source = override ?? self.source
    do {
      let delivery = try await source.fetch(ticket)
      do {
        try Task.checkCancellation()
        try await source.validate(delivery.lease)
        try validateBatch(delivery.batch)
        try await store.commit(
          delivery.batch, ticket: ticket, lease: delivery.lease, now: delivery.receivedAt,
          showLatest: showLatest)
        await source.release(delivery.lease)
        return delivery.batch
      } catch {
        await source.release(delivery.lease)
        throw error
      }
    } catch {
      await store.fail(ticket, reason: Self.failure(of: error))
      throw error
    }
  }
  private func save(_ binding: TimelineBinding) async throws -> Bool {
    try await saveResult(binding) == .saved
  }
  private func saveResult(_ binding: TimelineBinding) async throws -> TimelineCacheSaveResult {
    do {
      try await persist(binding)
      return .saved
    } catch is CancellationError {
      throw CancellationError()
    } catch TimelineCacheError.oversized {
      return .oversized
    } catch {
      return .failed
    }
  }
  /// How a failed load ends for its page. A read that found no network path is `.offline`,
  /// whether the pipeline or a material page load reported it.
  public static func failure(of error: any Error) -> TimelineFailure {
    ApplicationErrors.timelineFailure(of: error)
  }
  public func viewport(_ anchor: ViewportAnchor?, binding: TimelineBinding, observation: UInt64)
    async throws
  {
    try await store.setViewport(anchor, binding: binding, observation: observation)
  }
  public func saveViewport(binding: TimelineBinding) async throws {
    let anchor = try await store.viewport(binding)
    try await cache.updateViewport(
      anchor, query: binding.query, owner: binding.account)
  }
  private func persist(_ binding: TimelineBinding) async throws {
    let ticket = try await cache.prepareWrite(query: binding.query, owner: binding.account)
    let archive = try await store.archive(binding)
    guard archive.fetchedAt != nil || !archive.entries.isEmpty else { return }
    try await cache.write(archive, ticket: ticket)
  }
  /// Unbinds a page slot that was never installed or shown, releasing store memory and
  /// observers without writing its viewport over the cached reading position.
  package func discard(_ binding: TimelineBinding) async {
    await store.unbind(binding)
  }

  public func close(
    _ binding: TimelineBinding, viewport: ViewportAnchor? = nil, observation: UInt64? = nil
  ) async {
    let previous = closingTasks[binding.query]?.task
    let id = UUID()
    let store = self.store
    let cache = self.cache
    let task = Task {
      await previous?.value
      guard
        let closed = try? await store.closeForViewport(
          binding, viewport: viewport, observation: observation),
        closed.hasEntries
      else { return }
      // Closing updates only the anchor in the latest file; it cannot replay an older page body over it.
      try? await cache.updateViewport(
        closed.viewport, query: binding.query, owner: binding.account)
    }
    closingTasks[binding.query] = PendingClose(id: id, task: task)
    await task.value
    if closingTasks[binding.query]?.id == id { closingTasks.removeValue(forKey: binding.query) }
  }
}
