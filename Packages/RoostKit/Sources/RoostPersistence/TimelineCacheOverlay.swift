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
    let projection: PostProjection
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
  private(set) var observedPosts: [PostIdentity: PostProjection] = [:]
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
    var post = PostRecord(id: projection.post.id)
    for action in PostAction.allCases {
      post.counts[action.count] = projection.post.counts[action.count]
    }
    var viewer = ViewerState(account: projection.viewer.account)
    viewer.revision = projection.viewer.revision
    for action in PostAction.allCases {
      viewer.fields[action.field] = projection.viewer.fields[action.field]
    }
    return PostProjection(post: post, viewer: viewer, version: projection.version)
  }

  /// Keeps the memory-only observations of `other` when this overlay was reloaded from disk.
  mutating func carryObservations(from other: TimelineCacheOverlay) {
    guard observedPosts.isEmpty, other.account == account else { return }
    observedPosts = other.observedPosts
    observedOrder = other.observedOrder
    observedClock = other.observedClock
  }

  private mutating func noteObserved(_ projection: PostProjection) {
    let id = projection.post.id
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
      let incoming = Self.compact(projection)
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
      if let old = interactions[id], old.projection != incoming {
        interactions[id] = Interaction(action: old.action, projection: incoming)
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
    var projection = Self.compact(value.projection)
    if let newer = observedPosts[projection.post.id], let before = projection.version,
      let after = newer.version, before.store == after.store, before.revision < after.revision
    {
      projection = newer
    }
    noteObserved(projection)
    interactions[projection.post.id] = Interaction(action: value.action, projection: projection)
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
    let postIDs = Set(archive.posts.map { $0.post.id })
    if includingConfirmedFacts || pageRevision < revision {
      result = try result.applyingPostInteractions(
        Dictionary(
          uniqueKeysWithValues:
            postIDs.compactMap { id in interactions[id].map { (id, $0.projection) } }))
      for id in postIDs {
        if let removal = removals[id] {
          result = result.applyingRepostRemoval(removal.confirmation)
        }
      }
      for user in archive.users {
        if let value = relationships[user.id] { result = try result.replacingRelationship(value) }
      }
      if let ownProfile { result = result.replacingUser(ownProfile) }
    }
    result = result.retiringReposts(removedReposts)
      .applyingPostDeletions(deletedPosts)
      .applyingListChanges(deleted: deletedLists, updated: listUpdates.mapValues(\.summary))
    for (post, change) in management where pageRevision < change.revision {
      let ownProfile =
        change.profileRevision.map { pageRevision < $0 } == true
        && [TimelineKind.user, .userName].contains(query.timeline)
        && (query.owner == account.userID
          || archive.entries.contains { entry in
            guard entry.id.entryID == ProfileHeaderEntry.entryID,
              case .item(.user(let user)) = entry.content
            else { return false }
            return user.userID == account.userID
          })
      let conversation =
        [TimelineKind.post, .hiddenReplies].contains(query.timeline)
        && (query.owner == post.postID || postIDs.contains(post))
      if ownProfile || conversation { result = result.requiringRefresh() }
    }
    return result
  }

  func validate() throws {
    func post(_ id: PostIdentity) -> Bool { id.provider == account.provider && !id.postID.isEmpty }
    func projection(_ value: PostProjection) -> Bool {
      post(value.post.id) && value.viewer.account == account && value.post.content == nil
        && value.post.media == nil && value.post.card == nil
    }
    guard formatVersion == Self.currentFormat,
      interactions.allSatisfy({
        $0.key == $0.value.projection.post.id && projection($0.value.projection)
      }),
      observedPosts.allSatisfy({ $0.key == $0.value.post.id && projection($0.value) }),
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
