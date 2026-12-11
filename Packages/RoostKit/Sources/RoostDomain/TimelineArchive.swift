public import Foundation
public import RoostIdentity

/// Durable cache payload. No loading state, credentials, session generation or scroll effects.
public struct TimelineArchive: Sendable, Codable, Equatable {
  public let query: QueryIdentity
  public private(set) var entries: [TimelineEntry]
  public private(set) var cursors: [CursorPosition: TimelineCursor]
  public private(set) var posts: [PostProjection]
  public private(set) var users: [UserRecord]
  public private(set) var viewport: ViewportAnchor?
  public private(set) var fetchedAt: Date?
  /// Terminal pagination survives relaunch; in-flight requests never do.
  public private(set) var exhaustedDirections: Set<LoadDirection>?
  public private(set) var unreadEntries: [String: Bool]?
  /// Omitted fields stay unknown after relaunch.
  public private(set) var relationships: [UserRelationship]?
  /// Local confirmed repost event removals.
  public private(set) var removedReposts: Set<PostIdentity>?
  /// Only locally confirmed deletions suppress later bodies.
  public private(set) var deletedPosts: Set<PostIdentity>?
  /// Only independently confirmed local list deletions. Missing headers never add to this set.
  public private(set) var deletedLists: Set<String>?
  public private(set) var windowCheckpoints: [TimelineWindowCheckpoint]?
  public private(set) var earlierWindow: TimelineWindowCheckpoint?
  public private(set) var laterWindow: TimelineWindowCheckpoint?
  public private(set) var windowGaps: [String: Set<String>]?
  public private(set) var windowWasTrimmed: Bool?

  public init(snapshot: TimelineSnapshot) {
    query = snapshot.state.query
    entries = snapshot.state.entries
    cursors = snapshot.state.cursors
    viewport = snapshot.state.viewport
    fetchedAt = snapshot.state.fetchedAt
    unreadEntries = snapshot.state.unreadEntries.isEmpty ? nil : snapshot.state.unreadEntries
    removedReposts = snapshot.removedReposts.isEmpty ? nil : snapshot.removedReposts
    deletedPosts = snapshot.deletedPosts.isEmpty ? nil : snapshot.deletedPosts
    deletedLists = snapshot.deletedLists.isEmpty ? nil : snapshot.deletedLists
    windowCheckpoints =
      snapshot.state.windowCheckpoints.isEmpty ? nil : snapshot.state.windowCheckpoints
    earlierWindow = snapshot.state.earlierWindow
    laterWindow = snapshot.state.laterWindow
    windowGaps = snapshot.state.windowGaps.isEmpty ? nil : snapshot.state.windowGaps
    windowWasTrimmed = snapshot.state.windowWasTrimmed ? true : nil
    let ended = Set(
      snapshot.state.loads.compactMap { direction, state in
        state == .exhausted ? direction : nil
      })
    exhaustedDirections = ended.isEmpty ? nil : ended
    let referenced = TimelineEntityReferences(entries: entries) { snapshot.posts[$0]?.post }
    let postIDs = referenced.posts
    let userIDs = referenced.users
    posts = postIDs.compactMap { snapshot.posts[$0] }.sorted {
      $0.post.id.postID < $1.post.id.postID
    }
    users = userIDs.compactMap { snapshot.users[$0] }.sorted { $0.id.userID < $1.id.userID }
    let saved = userIDs.compactMap { snapshot.relationships[$0] }.sorted {
      $0.user.userID < $1.user.userID
    }
    relationships = saved.isEmpty ? nil : saved
  }

  /// Bounded single-entity profile archive written by zero-slot user lookups so offline mention
  /// suggestions and entity recovery observe the fetched profile under normal cache rules.
  public init(
    query: QueryIdentity, users: [UserRecord], relationships: [UserRelationship] = [],
    fetchedAt: Date
  ) {
    self.query = query
    entries = []
    cursors = [:]
    posts = []
    var seenUsers: Set<UserIdentity> = []
    let uniqueUsers = users.filter { seenUsers.insert($0.id).inserted }
      .sorted { $0.id.userID < $1.id.userID }
    self.users = uniqueUsers
    let validUserIDs = Set(uniqueUsers.map(\.id))
    let uniqueRelationships = relationships.filter {
      $0.account == query.account && validUserIDs.contains($0.user)
    }.sorted { $0.user.userID < $1.user.userID }
    self.relationships = uniqueRelationships.isEmpty ? nil : uniqueRelationships
    self.fetchedAt = fetchedAt
  }

  public func boundedWindow() -> TimelineArchive { boundedWindowIfTrimmed() ?? self }

  /// The bounded archive, or nil when the window already fits and nothing would change.
  func boundedWindowIfTrimmed() -> TimelineArchive? {
    var state = TimelineState(query: query)
    state.entries = entries
    state.cursors = cursors
    state.unreadEntries = unreadEntries ?? [:]
    state.viewport = viewport
    state.fetchedAt = fetchedAt
    state.windowCheckpoints = windowCheckpoints ?? []
    state.earlierWindow = earlierWindow
    state.laterWindow = laterWindow
    state.windowGaps = windowGaps ?? [:]
    state.windowWasTrimmed = windowWasTrimmed ?? false
    for direction in exhaustedDirections ?? [] { state.loads[direction] = .exhausted }
    let trimmed = TimelineWindow.trim(&state)
    guard
      trimmed || state.windowCheckpoints != (windowCheckpoints ?? [])
        || state.windowGaps != (windowGaps ?? [:])
        || state.earlierWindow != earlierWindow || state.laterWindow != laterWindow
    else { return nil }
    let ids = Set(state.entries.map { $0.id.entryID })
    state.viewport = viewport.flatMap { ids.contains($0.entryID) ? $0 : nil }
    // The old tail has been discarded. The initial remote read must supply its new boundary.
    if trimmed { state.fetchedAt = nil }
    let binding = TimelineBinding(
      slotID: UUID(), identity: UUID(), query: query,
      account: AccountRef(id: query.account, sessionGeneration: 0))
    return TimelineArchive(
      snapshot: TimelineSnapshot(
        binding: binding, state: state,
        posts: Dictionary(uniqueKeysWithValues: posts.map { ($0.post.id, $0) }),
        users: Dictionary(uniqueKeysWithValues: users.map { ($0.id, $0) }),
        relationships: Dictionary(
          uniqueKeysWithValues: (relationships ?? []).map { ($0.user, $0) }),
        removedReposts: removedReposts ?? [], deletedPosts: deletedPosts ?? [],
        deletedLists: deletedLists ?? []))
  }

  public func replacingViewport(_ anchor: ViewportAnchor?) -> TimelineArchive {
    var copy = self
    copy.viewport = anchor.flatMap { anchor in
      entries.contains { $0.id.entryID == anchor.entryID } ? anchor : nil
    }
    return copy
  }
  /// Keeps the saved reading position and content while requiring a new server read.
  public func requiringRefresh() -> TimelineArchive {
    var copy = self
    copy.fetchedAt = nil
    return copy
  }

  public func applyingListChanges(
    deleted: Set<String>, updated: [String: ListSummary] = [:]
  ) -> TimelineArchive {
    var copy = self
    let removed = (deletedLists ?? []).union(deleted)
    copy.deletedLists = removed.isEmpty ? nil : removed
    if [TimelineKind.list, .listMembers].contains(query.timeline),
      query.owner.map({ removed.contains($0) }) == true
    {
      copy.entries = []
      copy.cursors = [:]
      copy.exhaustedDirections = [.append, .prepend]
    } else {
      copy.entries = ListTimelineProjection.entries(entries, deleted: removed, updated: updated)
    }
    let kept = Set(copy.entries.map { $0.id.entryID })
    copy.unreadEntries = unreadEntries?.filter { kept.contains($0.key) }
    copy.viewport = viewport.flatMap { kept.contains($0.entryID) ? $0 : nil }
    return copy
  }

  /// A cache overlay transforms the referenced page once, regardless of confirmation count.
  public func applyingPostInteractions(_ values: [PostIdentity: PostProjection]) throws
    -> TimelineArchive
  {
    guard
      values.allSatisfy({ $0.key == $0.value.post.id && $0.value.viewer.account == query.account })
    else { throw TimelineError.wrongQuery }
    var copy = self
    copy.posts = posts.map { old in
      guard let incoming = values[old.post.id] else { return old }
      if let before = old.version, let after = incoming.version,
        before.store == after.store, before.revision > after.revision
      {
        return old
      }
      var post = old.post
      var viewer = old.viewer
      for action in PostAction.allCases {
        viewer.fields[action.field] = incoming.viewer.fields[action.field]
        post.counts[action.count] = incoming.post.counts[action.count]
      }
      // The projection contains all currently known facts, including fields a read cleared.
      // An unknown value must not resurrect an older flag or total from this saved copy.
      viewer.revision = incoming.viewer.revision
      return PostProjection(post: post, viewer: viewer, version: incoming.version)
    }
    return copy.applyingPostDeletions(deletedPosts ?? [])
  }

  /// A pre-confirmation archive cannot overwrite a newer copy from the same entity store.
  /// New process scopes remain independent, and genuinely newer server reads still win.
  public func preservingNewerPosts(from saved: TimelineArchive) -> TimelineArchive {
    guard query == saved.query else { return self }
    let prior = Dictionary(uniqueKeysWithValues: saved.posts.map { ($0.post.id, $0) })
    var copy = self
    copy.posts = posts.map { post in
      guard let old = prior[post.post.id], let before = old.version, let after = post.version,
        before.store == after.store, before.revision > after.revision
      else { return post }
      return old
    }
    let priorUsers = Dictionary(uniqueKeysWithValues: saved.users.map { ($0.id, $0) })
    copy.users = users.map { user in
      guard let old = priorUsers[user.id], let before = old.fetchedAt, let after = user.fetchedAt,
        before > after
      else { return user }
      return old
    }
    return copy
  }

  public func replacingUser(_ user: UserRecord) -> TimelineArchive {
    var copy = self
    copy.users = users.map { old in
      guard old.id == user.id else { return old }
      if let before = old.fetchedAt, let after = user.fetchedAt, before > after { return old }
      return user
    }
    return copy
  }

  /// Replace only explicitly known relationship fields, without extending page freshness.
  public func replacingRelationship(_ value: UserRelationship) throws -> TimelineArchive {
    guard value.account == query.account else { throw TimelineError.wrongQuery }
    var copy = self
    guard users.contains(where: { $0.id == value.user }) else { return copy }
    var saved = relationships ?? []
    if let index = saved.firstIndex(where: { $0.user == value.user }) {
      if let old = saved[index].fetchedAt, let new = value.fetchedAt, old > new { return copy }
      var merged = saved[index]
      merged.fields.merge(value.fields) { _, new in new }
      merged.fetchedAt = value.fetchedAt
      merged.revision = value.revision
      saved[index] = merged
    } else {
      saved.append(value)
    }
    copy.relationships = saved.sorted { $0.user.userID < $1.user.userID }
    return copy
  }

  public func validate() throws {
    let userIDs = Set(users.map(\.id))
    let entryIDs = Set(entries.map { $0.id.entryID })
    guard entries.allSatisfy({ $0.id.query == query }),
      entryIDs.count == entries.count,
      Set(posts.map(\.post.id)).count == posts.count,
      userIDs.count == users.count,
      unreadEntries?.keys.allSatisfy({ entryIDs.contains($0) }) ?? true,
      posts.allSatisfy({ $0.viewer.account == query.account }),
      (relationships ?? []).allSatisfy({ relationship in
        relationship.account == query.account && userIDs.contains(relationship.user)
      }), Set((relationships ?? []).map(\.user)).count == (relationships ?? []).count,
      (removedReposts ?? []).allSatisfy({
        $0.provider == query.account.provider && !$0.postID.isEmpty
      }),
      (deletedPosts ?? []).allSatisfy({
        $0.provider == query.account.provider && !$0.postID.isEmpty
      }), (deletedLists ?? []).allSatisfy({ !$0.isEmpty && $0.utf8.count <= 1024 }),
      (windowCheckpoints ?? []).count <= TimelineWindow.maximumCheckpoints,
      (windowCheckpoints ?? []).allSatisfy(\.isValid),
      earlierWindow.map({ (windowCheckpoints ?? []).contains($0) }) ?? true,
      laterWindow.map({ (windowCheckpoints ?? []).contains($0) }) ?? true
    else { throw TimelineError.wrongQuery }
  }

  public func ownReposts(of removal: ConfirmedRepostRemoval) -> Set<PostIdentity> {
    var result: Set<PostIdentity> = []
    for entry in entries {
      let items: [TimelineItemContent]
      switch entry.content {
      case .item(let item): items = [item]
      case .module(let children): items = children.map(\.content)
      }
      result.formUnion(items.compactMap { removal.matchingOuterPost($0, account: query.account) })
    }
    let actor = UserIdentity(provider: query.account.provider, userID: query.account.userID)
    result.formUnion(
      posts.compactMap {
        $0.post.id != removal.original && $0.post.author == actor
          && $0.post.repost?.identity == removal.original ? $0.post.id : nil
      })
    return result
  }

  public func retiringReposts(_ identities: Set<PostIdentity>) -> TimelineArchive {
    var copy = self
    let retired = (removedReposts ?? []).union(identities)
    copy.removedReposts = retired.isEmpty ? nil : retired
    return copy
  }

  /// Keep occurrence/event identities, cursors, viewport and page age. Remove the old content
  /// of each confirmed original rather than deleting other posts which quote or repost it.
  public func applyingPostDeletions(_ identities: Set<PostIdentity>) -> TimelineArchive {
    var copy = self
    let deleted = (deletedPosts ?? []).union(identities)
    copy.deletedPosts = deleted.isEmpty ? nil : deleted
    copy.posts = posts.map { projection in
      if deleted.contains(projection.post.id) { return projection.deleted() }
      guard let original = projection.post.repost?.identity, deleted.contains(original) else {
        return projection
      }
      return PostProjection(
        post: projection.post.withoutRepostedContent(), viewer: projection.viewer,
        version: projection.version)
    }
    return copy
  }

  /// Preserve content, cursors, viewport and freshness; update only the confirmed interaction.
  public func applyingRepostRemoval(_ removal: ConfirmedRepostRemoval) -> TimelineArchive {
    var copy = retiringReposts(removal.outerPosts.union(ownReposts(of: removal)))
    copy.posts = posts.map { projection in
      guard projection.post.id == removal.original else { return projection }
      if let saved = projection.version, let incoming = removal.version,
        saved.store == incoming.store, saved.revision > incoming.revision
      {
        return projection
      }
      var viewer = projection.viewer
      var post = projection.post
      viewer.fields[.reposted] = false
      post.counts[.reposts] = removal.repostCount
      return PostProjection(
        post: post, viewer: viewer, version: removal.version ?? projection.version)
    }
    return copy
  }

  var entityDelta: EntityDelta {
    var delta = EntityDelta()
    for projection in posts {
      let record = projection.post
      var patch = PostPatch(id: record.id)
      patch.author = record.author.map(FieldInput.value) ?? .missing
      patch.content = record.content.map(FieldInput.value) ?? .missing
      patch.articlePreview = record.articlePreview.map(FieldInput.value) ?? .missing
      patch.communityNote = record.communityNote.map(FieldInput.value) ?? .missing
      patch.card = record.card.map(FieldInput.value) ?? .missing
      patch.createdAt = record.createdAt.map(FieldInput.value) ?? .missing
      patch.source = record.source.map(FieldInput.value) ?? .missing
      // A cached Allow is not a new complete detail read. It cannot lift a prohibition
      // learned from another cached page or a current read.
      patch.media =
        record.media.map { media in
          .value(
            media.map { item in
              item.allowDownload == true && item.downloadPermissionIsComplete == true
                ? item.replacingDownloadPermission(true, complete: false) : item
            })
        } ?? .missing
      patch.quote = record.quote.map(FieldInput.value) ?? .missing
      patch.repost = record.repost.map(FieldInput.value) ?? .missing
      patch.replyTo = record.replyTo.map(FieldInput.value) ?? .missing
      patch.replyAuthor = record.replyAuthor.map(FieldInput.value) ?? .missing
      patch.conversation = record.conversation.map(FieldInput.value) ?? .missing
      patch.counts = record.counts.mapValues(FieldInput.value)
      patch.translatable = record.translatable.map(FieldInput.value) ?? .missing
      patch.translation = record.translation.map(FieldInput.value) ?? .missing
      patch.language = record.language.map(FieldInput.value) ?? .missing
      patch.editHistory = record.editHistory.map(FieldInput.value) ?? .missing
      patch.disclosure = record.disclosure.map(FieldInput.value) ?? .missing
      patch.mediaWarning = record.mediaWarning.map(FieldInput.value) ?? .missing
      patch.possiblySensitive = record.possiblySensitive.map(FieldInput.value) ?? .missing
      delta.posts.append(patch)
      var viewerPatch = PostViewerPatch(
        account: query.account, post: record.id,
        fields: projection.viewer.fields.mapValues(FieldInput.value),
        visibility: projection.viewer.visibility.map(FieldInput.value) ?? .missing)
      viewerPatch.conversationMuted =
        projection.viewer.conversationMuted.map(FieldInput.value) ?? .missing
      delta.postViewers.append(viewerPatch)
    }
    for record in users {
      var patch = UserPatch(id: record.id, fetchedAt: record.fetchedAt ?? .distantPast)
      patch.name = record.name.map(FieldInput.value) ?? .missing
      patch.username = record.username.map(FieldInput.value) ?? .missing
      patch.avatarURL = record.avatarURL.map(FieldInput.value) ?? .missing
      patch.bio = record.bio.map(FieldInput.value) ?? .missing
      func detail<Value: Sendable>(_ value: Value?, field: String) -> FieldInput<Value> {
        value.map(FieldInput.value)
          ?? (record.knownProfileDetails?.contains(field) == true ? .null : .missing)
      }
      patch.bannerURL = detail(record.bannerURL, field: "banner")
      patch.location = detail(record.location, field: "location")
      patch.website = detail(record.website, field: "website")
      patch.joinedAt = detail(record.joinedAt, field: "joinedAt")
      patch.protected = detail(record.protected, field: "protected")
      patch.followers = record.followers.map(FieldInput.value) ?? .missing
      patch.following = record.following.map(FieldInput.value) ?? .missing
      patch.posts = record.posts.map(FieldInput.value) ?? .missing
      patch.visibility = record.visibility.map(FieldInput.value) ?? .missing
      delta.users.append(patch)
    }
    delta.relationships = (relationships ?? []).map {
      RelationshipPatch(
        account: $0.account, user: $0.user,
        fetchedAt: $0.fetchedAt ?? .distantPast, fields: $0.fields.mapValues(FieldInput.value))
    }
    return delta
  }
}

public struct TimelineReplayTicket: Sendable {
  let binding: TimelineBinding
  let generation: UInt64
  let id: UUID
}
