import Foundation
import RoostDomain
import RoostIdentity

/// Account-scoped confirmed facts, independent of page bodies and their freshness. The
/// compact post projections carry interaction fields only, never text/media/private bodies.
/// `observedPosts` stays in memory only: its versions come from the process-local store, so it
/// is bounded and never written to disk.
struct TimelineCacheOverlay: Codable, Sendable {
  struct Interaction: Codable, Sendable {
    let action: PostAction
    fileprivate let compactProjection: CompactPostProjection

    var projection: PostProjection { compactProjection.projection }

    init(action: PostAction, projection: PostProjection) {
      self.action = action
      compactProjection = CompactPostProjection(projection)
    }

    fileprivate init(action: PostAction, compactProjection: CompactPostProjection) {
      self.action = action
      self.compactProjection = compactProjection
    }

    private enum CodingKeys: String, CodingKey {
      case action
      case compactProjection = "projection"
    }
  }
  struct Removal: Codable, Sendable {
    let original: PostIdentity
    var outerPosts: Set<PostIdentity>
    let repostCount: Int?
    let version: PostProjectionVersion?
    var confirmation: ConfirmedRepostRemoval {
      var value = ConfirmedRepostRemoval(
        original: original, outerPosts: outerPosts, repostCount: repostCount)
      value.version = version
      return value
    }
  }
  struct Management: Codable, Sendable {
    let profileRevision: UInt64?
    let revision: UInt64
  }
  struct ListUpdate: Codable, Sendable {
    let summary: ListSummary
    let confirmedAt: Date
    let revision: UInt64
  }
  /// Older bases and their journals are discarded on load; newer ones are never rewritten.
  static let currentFormat = 3
  let formatVersion: Int
  let account: AccountID
  var revision: UInt64 = 0
  var interactions: [PostIdentity: Interaction] = [:]
  private(set) var observedPosts: [PostIdentity: CompactPostProjection] = [:]
  private var observedOrder: [PostIdentity: UInt64] = [:]
  private var observedClock: UInt64 = 0
  static let maximumObservedPosts = 4_096

  var ownReposts: [PostIdentity: Set<PostIdentity>] = [:]
  var removals: [PostIdentity: Removal] = [:]
  var deletedPosts: Set<PostIdentity> = []
  var removedReposts: Set<PostIdentity> = []
  var deletedLists: Set<String> = []
  var listUpdates: [String: ListUpdate] = [:]
  var relationships: [UserIdentity: UserRelationship] = [:]
  var ownProfile: UserRecord?
  var management: [PostIdentity: Management] = [:]

  private enum CodingKeys: String, CodingKey {
    case formatVersion, account, revision, interactions, ownReposts, removals, deletedPosts
    case removedReposts, deletedLists, listUpdates, relationships, ownProfile, management
  }

  var hasConfirmedFacts: Bool {
    revision > 0 || !interactions.isEmpty || !removals.isEmpty || !deletedPosts.isEmpty
      || !removedReposts.isEmpty || !deletedLists.isEmpty || !listUpdates.isEmpty
      || !relationships.isEmpty || ownProfile != nil || !management.isEmpty
  }

  init(account: AccountID) {
    self.account = account
    formatVersion = Self.currentFormat
  }

  static func compact(_ projection: PostProjection) -> PostProjection {
    CompactPostProjection(compacting: projection).projection
  }

  /// Keeps the memory-only observations of `other` when this overlay was reloaded from disk.
  mutating func carryObservations(from other: TimelineCacheOverlay) {
    guard observedPosts.isEmpty, other.account == account else { return }
    observedPosts = other.observedPosts
    observedOrder = other.observedOrder
    observedClock = other.observedClock
  }

  private mutating func noteObserved(_ projection: CompactPostProjection) {
    let id = projection.postID
    observedPosts[id] = projection
    observedClock += 1
    observedOrder[id] = observedClock
    guard observedPosts.count > Self.maximumObservedPosts else { return }
    // Evict the least recently observed quarter at once so eviction stays amortized O(1).
    let victims = observedOrder.sorted { $0.value < $1.value }
      .prefix(observedPosts.count - Self.maximumObservedPosts * 3 / 4)
    for (victim, _) in victims {
      observedPosts.removeValue(forKey: victim)
      observedOrder.removeValue(forKey: victim)
    }
  }

  /// Folds a page into the overlay and reports whether any field stored on disk changed.
  @discardableResult
  mutating func observe(_ archive: TimelineArchive) -> Bool {
    let before = (deletedPosts.count, removedReposts.count, deletedLists.count)
    deletedPosts.formUnion(archive.deletedPosts ?? [])
    removedReposts.formUnion(archive.removedReposts ?? [])
    deletedLists.formUnion(archive.deletedLists ?? [])
    var changed = before != (deletedPosts.count, removedReposts.count, deletedLists.count)
    for projection in archive.posts {
      let id = projection.post.id
      let incoming = CompactPostProjection(compacting: projection)
      if let old = observedPosts[id], let before = old.version, let after = incoming.version,
        before.store == after.store, before.revision > after.revision
      {
        continue
      }
      noteObserved(incoming)
      if let removal = removals[id], let before = removal.version, let after = incoming.version,
        before.store != after.store || before.revision < after.revision
      {
        removals.removeValue(forKey: id)
        changed = true
      }
      // A genuinely newer read wins over a confirmation; a pre-confirmation store revision
      // does not. Revisions from a new process remain independent.
      if let old = interactions[id], old.compactProjection != incoming {
        interactions[id] = Interaction(action: old.action, compactProjection: incoming)
        changed = true
      }
      if let original = projection.post.repost?.identity,
        projection.post.author == UserIdentity(provider: account.provider, userID: account.userID),
        original != id, ownReposts[original, default: []].insert(id).inserted
      {
        changed = true
      }
    }
    func collect(_ item: TimelineItemContent) {
      guard case .post(_, let repost?) = item, let original = repost.original.identity,
        repost.actor == UserIdentity(provider: account.provider, userID: account.userID),
        original != repost.outerPost
      else { return }
      if ownReposts[original, default: []].insert(repost.outerPost).inserted { changed = true }
    }
    for entry in archive.entries {
      switch entry.content {
      case .item(let item): collect(item)
      case .module(let children): for child in children { collect(child.content) }
      }
    }
    if let fetchedAt = archive.fetchedAt {
      func observeList(_ item: TimelineItemContent) {
        guard case .list(let value) = item, let old = listUpdates[value.id],
          fetchedAt > old.confirmedAt
        else { return }
        listUpdates[value.id] = ListUpdate(
          summary: value, confirmedAt: old.confirmedAt, revision: old.revision)
        changed = true
      }
      for entry in archive.entries {
        switch entry.content {
        case .item(let item): observeList(item)
        case .module(let children): for child in children { observeList(child.content) }
        }
      }
    }
    return changed
  }

  mutating func confirm(_ value: ConfirmedPostInteraction) {
    var projection = CompactPostProjection(compacting: value.projection)
    if let newer = observedPosts[projection.postID], let before = projection.version,
      let after = newer.version, before.store == after.store, before.revision < after.revision
    {
      projection = newer
    }
    noteObserved(projection)
    interactions[projection.postID] = Interaction(
      action: value.action, compactProjection: projection)
  }

  func apply(
    _ archive: TimelineArchive, pageRevision: UInt64, includingConfirmedFacts: Bool = false
  )
    throws -> TimelineArchive?
  {
    let query = archive.query
    guard query.account == account else { throw TimelineCacheError.wrongOwner }
    // A page snapshot that recorded a higher overlay revision than the overlay on disk
    // cannot be trusted because its confirmed-facts file was removed or downgraded.
    guard pageRevision <= revision else { return nil }
    if query.timeline == .listMembers, let list = query.owner,
      let update = listUpdates[list], pageRevision < update.revision, !deletedLists.contains(list)
    {
      return nil
    }
    var result = archive
    let applyConfirmedFacts = includingConfirmedFacts || pageRevision < revision
    let needsPostIDs =
      (applyConfirmedFacts && (!interactions.isEmpty || !removals.isEmpty))
      || (!management.isEmpty && (query.timeline == .post || query.timeline == .hiddenReplies))
    let postIDs = needsPostIDs ? Set(archive.posts.lazy.map { $0.post.id }) : []
    if applyConfirmedFacts {
      var pageInteractions: [PostIdentity: PostProjection] = [:]
      var pageRemovals: [ConfirmedRepostRemoval] = []
      for id in postIDs {
        if let fact = interactions[id] { pageInteractions[id] = fact.projection }
        if let removal = removals[id] { pageRemovals.append(removal.confirmation) }
      }
      result = try result.applyingPostInteractions(pageInteractions)
        .applyingRepostRemovals(pageRemovals)
      if !relationships.isEmpty {
        let changes = archive.users.compactMap { relationships[$0.id] }
        result = try result.replacingRelationships(changes)
      }
      if let ownProfile { result = result.replacingUser(ownProfile) }
    }
    result = result.retiringReposts(removedReposts)
      .applyingPostDeletions(deletedPosts)
      .applyingListChanges(deleted: deletedLists, updated: listUpdates.mapValues(\.summary))
    if !management.isEmpty {
      if query.timeline == .user || query.timeline == .userName {
        let hasProfileChange = management.values.contains { change in
          pageRevision < change.revision && change.profileRevision.map { pageRevision < $0 } == true
        }
        if hasProfileChange,
          query.owner == account.userID
            || archive.entries.contains(where: { entry in
              guard entry.id.entryID == ProfileHeaderEntry.entryID,
                case .item(.user(let user)) = entry.content
              else { return false }
              return user.userID == account.userID
            })
        {
          result = result.requiringRefresh()
        }
      } else if query.timeline == .post || query.timeline == .hiddenReplies {
        if management.contains(where: { post, change in
          pageRevision < change.revision && (query.owner == post.postID || postIDs.contains(post))
        }) {
          result = result.requiringRefresh()
        }
      }
    }
    return result
  }

  func validate() throws {
    func post(_ id: PostIdentity) -> Bool { id.provider == account.provider && !id.postID.isEmpty }
    guard formatVersion == Self.currentFormat,
      interactions.allSatisfy({
        $0.value.compactProjection.isValid(for: $0.key, account: account)
      }),
      observedPosts.allSatisfy({ $0.value.isValid(for: $0.key, account: account) }),
      ownReposts.allSatisfy({ post($0.key) && $0.value.allSatisfy(post) }),
      removals.allSatisfy({
        $0.key == $0.value.original && post($0.key) && $0.value.outerPosts.allSatisfy(post)
      }),
      deletedPosts.allSatisfy(post), removedReposts.allSatisfy(post),
      deletedLists.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 1024 }),
      listUpdates.allSatisfy({ $0.key == $0.value.summary.id && !$0.key.isEmpty }),
      relationships.allSatisfy({ $0.key == $0.value.user && $0.value.account == account }),
      ownProfile.map({ $0.id == UserIdentity(provider: account.provider, userID: account.userID) })
        ?? true,
      management.allSatisfy({ post($0.key) })
    else { throw TimelineCacheError.wrongOwner }
  }
}

/// Atomic confirmed-fact mutations applied to an account's `TimelineCacheOverlay`.
enum TimelineCacheOverlayChange: Codable, Sendable {
  case ownProfile(UserRecord)
  case relationship(UserRelationship)
  case interaction(TimelineCacheOverlay.Interaction)
  case removal(TimelineCacheOverlay.Removal)
  case deletion(PostIdentity)
  case listUpdate(TimelineCacheOverlay.ListUpdate)
  case listDeletion(String)
  case management(PostIdentity, TimelineCacheOverlay.Management)

  func apply(to overlay: inout TimelineCacheOverlay) {
    switch self {
    case .ownProfile(let value):
      if let old = overlay.ownProfile?.fetchedAt, let new = value.fetchedAt, old > new { return }
      overlay.ownProfile = value
    case .relationship(let value):
      if var old = overlay.relationships[value.user] {
        if let before = old.fetchedAt, let after = value.fetchedAt, before > after { return }
        old.fields.merge(value.fields) { _, new in new }
        old.fetchedAt = value.fetchedAt
        old.revision = value.revision
        overlay.relationships[value.user] = old
      } else {
        overlay.relationships[value.user] = value
      }
    case .interaction(let value):
      overlay.confirm(ConfirmedPostInteraction(action: value.action, projection: value.projection))
    case .removal(let value):
      overlay.removedReposts.formUnion(value.outerPosts)
      overlay.removals[value.original] = value
    case .deletion(let post): overlay.deletedPosts.insert(post)
    case .listUpdate(let value): overlay.listUpdates[value.summary.id] = value
    case .listDeletion(let list):
      overlay.deletedLists.insert(list)
      overlay.listUpdates.removeValue(forKey: list)
    case .management(let post, let value): overlay.management[post] = value
    }
  }
}
