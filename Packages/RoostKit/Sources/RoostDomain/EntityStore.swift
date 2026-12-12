import Foundation
import RoostIdentity

public enum EntityStoreError: Error, Sendable { case wrongAccount, revisionExhausted }

/// Actor-owned state. TimelineStore commits entity and timeline changes together without an await.
struct EntityStore {
  private let identity = UUID()
  private let retention: TimelineEntityRetention
  init(retention: TimelineEntityRetention = TimelineEntityRetention(), revision: UInt64 = 0) {
    self.retention = retention
    self.revision = revision
  }
  fileprivate struct Versioned<Value: Sendable> {
    var value: Value
    var fieldOrders: [String: UInt64] = [:]
    var muteObservation: RequestObservation? = nil
    var downloadPermissions = DownloadPermissionObservations()
    var relationshipObservations: [RelationshipField: RequestObservation] = [:]
  }
  fileprivate struct Partition {
    var posts: [PostIdentity: Versioned<PostRecord>] = [:]
    var users: [UserIdentity: Versioned<UserRecord>] = [:]
    var viewers: [PostIdentity: Versioned<ViewerState>] = [:]
    var relationships: [UserIdentity: Versioned<UserRelationship>] = [:]
    var repostedBy: [PostIdentity: Set<PostIdentity>] = [:]
    /// Committed posts by their conversation, so a conversation flag reaches its members
    /// without scanning every post.
    var postsByConversation: [PostIdentity: Set<PostIdentity>] = [:]
    var bindings: [UUID: TimelineEntityReferences] = [:]
    var pinnedPosts: [PostIdentity: Int] = [:]
    var pinnedUsers: [UserIdentity: Int] = [:]
    var recentPosts = EntityRecency<PostIdentity>()
    var recentUsers = EntityRecency<UserIdentity>()
  }
  private var partitions: [AccountID: Partition] = [:]
  private var revision: UInt64 = 0

  /// Only changed rows are staged. Preparing can fail without changing the actor-owned store.
  struct Prepared {
    fileprivate let store: UUID
    fileprivate let account: AccountID
    fileprivate let expectedRevision: UInt64
    fileprivate let revision: UInt64
    fileprivate let partition: Partition
    let changedPosts: Set<PostIdentity>
    let changedUsers: Set<UserIdentity>
    var stagedEntityCount: Int {
      partition.posts.count + partition.users.count + partition.viewers.count
        + partition.relationships.count
    }
  }

  /// Media entries keep their identity order; only an entry this response restated without
  /// tags or a source inherits the earlier attribution.
  static func mergeMediaAttribution(_ media: [Media], previous: [Media]) -> [Media] {
    var known: [MediaIdentity: Media] = [:]
    for value in previous { known[value.id] = value }
    return media.map { value in
      guard let earlier = known[value.id] else { return value }
      let tags = value.taggedUsers ?? earlier.taggedUsers
      let source = value.sourceVideo ?? earlier.sourceVideo
      let permission = value.allowDownload ?? earlier.allowDownload
      let permitted =
        earlier.allowDownload == false && value.downloadPermissionIsComplete != true
        ? false : permission
      guard
        tags != value.taggedUsers || source != value.sourceVideo || permitted != value.allowDownload
      else { return value }
      return Media(
        id: value.id, kind: value.kind, previewURL: value.previewURL, alt: value.alt,
        width: value.width, height: value.height,
        durationMilliseconds: value.durationMilliseconds, variants: value.variants,
        taggedUsers: tags, sourceVideo: source, allowDownload: permitted,
        downloadPermissionIsComplete: value.downloadPermissionIsComplete)
    }
  }

  /// Three-state field merge: `.missing` preserves the existing value, `.null` explicitly clears
  /// it, and `.value` updates it only when `order` is at least the field's last recorded order.
  private static func merge<Value: Sendable>(
    _ patch: FieldInput<Value>, old: Value?, field: String, order: UInt64,
    orders: inout [String: UInt64]
  ) -> Value? {
    guard order >= (orders[field] ?? 0) else { return old }
    if order == 0, orders[field] != nil { return old }
    switch patch {
    case .missing: return old
    case .null:
      orders[field] = order
      return nil
    case .value(let value):
      orders[field] = order
      return value
    }
  }

  private static func translationSourceMatches(
    _ patch: PostPatch, content: PostContent?, contentOrder: UInt64, order: UInt64
  ) -> Bool {
    guard let content else { return false }
    switch patch.content {
    case .value(let source): return source.hasSameContent(as: content)
    case .missing:
      // A live partial update must not predate the current text. An archive has no
      // request order, so its translation must carry the original text instead.
      return order > 0 && order >= contentOrder
    case .null: return false
    }
  }

  private static func mergeMute(
    _ patch: FieldInput<Bool>?, into current: inout Versioned<ViewerState>,
    observation: RequestObservation?, order: UInt64
  ) {
    guard case .value(let value) = patch else { return }
    if let observation {
      if let installed = current.muteObservation, installed.owner == observation.owner {
        guard installed.clock == observation.clock, observation.sequence > installed.sequence else {
          return
        }
      }
      current.muteObservation = observation
    } else {
      guard current.muteObservation == nil else { return }
      current.value.conversationMuted = Self.merge(
        .value(value), old: current.value.conversationMuted, field: "conversationMuted",
        order: order, orders: &current.fieldOrders)
      return
    }
    current.value.conversationMuted = value
  }

  private static func propagateMute(
    _ muted: Bool, to id: PostIdentity, account: AccountID,
    committedViewer: Versioned<ViewerState>?,
    stagedViewers: inout [PostIdentity: Versioned<ViewerState>],
    observation: RequestObservation?, order: UInt64,
    nextRevision: () throws -> UInt64
  ) throws {
    var current =
      stagedViewers[id] ?? committedViewer ?? Versioned(value: ViewerState(account: account))
    let old = current.value
    let oldMuteOrder = current.muteObservation
    let oldUnscopedMuteOrder = current.fieldOrders["conversationMuted"]
    Self.mergeMute(.value(muted), into: &current, observation: observation, order: order)
    if current.value != old || current.muteObservation != oldMuteOrder
      || current.fieldOrders["conversationMuted"] != oldUnscopedMuteOrder
    {
      current.value.revision = try nextRevision()
      stagedViewers[id] = current
    }
  }

  mutating func resetConversationObservations(_ account: AccountID) {
    guard var partition = partitions[account] else { return }
    for id in partition.viewers.keys {
      partition.viewers[id]?.muteObservation = nil
      partition.viewers[id]?.fieldOrders["conversationMuted"] = nil
    }
    for id in partition.posts.keys {
      partition.posts[id]?.downloadPermissions = DownloadPermissionObservations()
    }
    partitions[account] = partition
  }

  func prepare(
    _ delta: EntityDelta, account: AccountID, order: UInt64,
    muteObservation: RequestObservation? = nil,
    deleting deleted: Set<PostIdentity> = [],
    protecting confirmed: Set<PostIdentity> = []
  ) throws -> Prepared {
    let delta = delta.restrictiveUnion()
    guard delta.postViewers.allSatisfy({ $0.account == account }),
      delta.relationships.allSatisfy({ $0.account == account })
    else { throw EntityStoreError.wrongAccount }
    var partition = Partition()
    var revision = self.revision
    func nextRevision() throws -> UInt64 {
      guard revision < UInt64.max else { throw EntityStoreError.revisionExhausted }
      revision += 1
      return revision
    }
    for patch in delta.posts {
      var current =
        partition.posts[patch.id] ?? partitions[account]?.posts[patch.id]
        ?? Versioned(value: PostRecord(id: patch.id))
      let old = current.value
      var value = old
      var orders = current.fieldOrders
      value.author = Self.merge(
        patch.author, old: old.author, field: "author", order: order, orders: &orders)
      let content = Self.merge(
        patch.content, old: old.content, field: "content", order: order, orders: &orders)
      if let content, let previous = old.content, content.hasSameContent(as: previous) {
        value.content = previous
      } else {
        value.content = content
      }
      value.articlePreview = Self.merge(
        patch.articlePreview, old: old.articlePreview, field: "article", order: order,
        orders: &orders)
      let incomingArticle: ArticlePreview?
      if case .value(let article) = patch.articlePreview {
        incomingArticle = article
      } else {
        incomingArticle = nil
      }
      value.articlePreview = current.downloadPermissions.merge(
        value.articlePreview, previous: old.articlePreview, incoming: incomingArticle,
        observation: muteObservation)
      value.communityNote = Self.merge(
        patch.communityNote, old: old.communityNote, field: "communityNote", order: order,
        orders: &orders)
      value.card = Self.merge(
        patch.card, old: old.card, field: "card", order: order, orders: &orders)
      if let card = value.card, let poll = card.poll {
        value.card = card.replacingPoll(poll.preservingSelection(from: old.card?.poll))
      }
      value.createdAt = Self.merge(
        patch.createdAt, old: old.createdAt, field: "createdAt", order: order, orders: &orders)
      value.editHistory = Self.merge(
        patch.editHistory ?? .missing, old: old.editHistory, field: "editHistory",
        order: order, orders: &orders)
      value.disclosure = Self.merge(
        patch.disclosure, old: old.disclosure, field: "disclosure", order: order,
        orders: &orders)
      var sensitive = patch.possiblySensitive ?? .missing
      if sensitive == .null { sensitive = .missing }
      if old.possiblySensitive == true, sensitive == .value(false),
        patch.sensitiveReadComplete != true
      {
        sensitive = .missing
      }
      value.possiblySensitive = Self.merge(
        sensitive, old: old.possiblySensitive, field: "possiblySensitive", order: order,
        orders: &orders)
      value.mediaWarning = Self.merge(
        patch.mediaWarning, old: old.mediaWarning, field: "mediaWarning", order: order,
        orders: &orders)
      value.source = Self.merge(
        patch.source, old: old.source, field: "source", order: order, orders: &orders)
      value.media = Self.merge(
        patch.media, old: old.media, field: "media", order: order, orders: &orders)
      // A partial object states only what it knows. People tagged on a photo and the post a
      // video came from stay as the earlier response stated them unless this one restates
      // them; an explicit empty tag list does clear them.
      if let current = value.media, let previous = old.media {
        value.media = Self.mergeMediaAttribution(current, previous: previous)
      }
      if let media = value.media {
        let incoming: [Media]
        if case .value(let items) = patch.media { incoming = items } else { incoming = [] }
        value.media = current.downloadPermissions.merge(
          media, previous: old.media ?? [], incoming: incoming, observation: muteObservation)
      }
      value.quote = Self.merge(
        patch.quote, old: old.quote, field: "quote", order: order, orders: &orders)
      value.repost = Self.merge(
        patch.repost, old: old.repost, field: "repost", order: order, orders: &orders)
      value.replyTo = Self.merge(
        patch.replyTo, old: old.replyTo, field: "replyTo", order: order, orders: &orders)
      value.replyAuthor = Self.merge(
        patch.replyAuthor, old: old.replyAuthor, field: "replyAuthor", order: order, orders: &orders
      )
      value.conversation = Self.merge(
        patch.conversation, old: old.conversation, field: "conversation", order: order,
        orders: &orders)
      for (key, patch) in patch.counts {
        value.counts[key] = Self.merge(
          patch, old: old.counts[key], field: "count." + key.rawValue, order: order, orders: &orders
        )
      }
      // Same-content responses retain the old text revision above. A changed or cleared
      // source invalidates both dependent fields and advances their ordering barrier.
      if value.content != old.content {
        value.translation = nil
        value.translatable = nil
        value.language = nil
        if old.content != nil || old.translation != nil || old.translatable != nil
          || old.language != nil
        {
          let contentOrder = orders["content"] ?? order
          for field in ["translation", "translatable", "language"] {
            orders[field] = max(orders[field] ?? 0, contentOrder)
          }
        }
      }
      if Self.translationSourceMatches(
        patch, content: value.content, contentOrder: orders["content"] ?? 0, order: order)
      {
        value.translatable = Self.merge(
          patch.translatable, old: value.translatable, field: "translatable", order: order,
          orders: &orders)
        value.translation = Self.merge(
          patch.translation, old: value.translation, field: "translation", order: order,
          orders: &orders)
        if let language = patch.language {
          value.language = Self.merge(
            language, old: value.language, field: "language", order: order, orders: &orders)
        }
      }
      if value != old { value.contentRevision = try nextRevision() }
      current.value = value
      current.fieldOrders = orders
      partition.posts[patch.id] = current
    }
    for patch in delta.users {
      var current =
        partition.users[patch.id] ?? partitions[account]?.users[patch.id]
        ?? Versioned(value: UserRecord(id: patch.id))
      let old = current.value
      var value = old
      var orders = current.fieldOrders
      value.name = Self.merge(
        patch.name, old: old.name, field: "name", order: order, orders: &orders)
      value.username = Self.merge(
        patch.username, old: old.username, field: "username", order: order, orders: &orders)
      value.avatarURL = Self.merge(
        patch.avatarURL, old: old.avatarURL, field: "avatar", order: order, orders: &orders)
      value.bio = Self.merge(patch.bio, old: old.bio, field: "bio", order: order, orders: &orders)
      value.bannerURL = Self.merge(
        patch.bannerURL, old: old.bannerURL, field: "banner", order: order, orders: &orders)
      value.location = Self.merge(
        patch.location, old: old.location, field: "location", order: order, orders: &orders)
      value.website = Self.merge(
        patch.website, old: old.website, field: "website", order: order, orders: &orders)
      value.joinedAt = Self.merge(
        patch.joinedAt, old: old.joinedAt, field: "joinedAt", order: order, orders: &orders)
      value.protected = Self.merge(
        patch.protected, old: old.protected, field: "protected", order: order, orders: &orders)
      value.verified = Self.merge(
        patch.verified ?? .missing, old: old.verified, field: "verified", order: order,
        orders: &orders)
      value.workExperience = Self.merge(
        patch.workExperience ?? .missing, old: old.workExperience, field: "workExperience",
        order: order, orders: &orders)
      let known = Set(
        ["banner", "location", "website", "joinedAt", "protected"].filter { orders[$0] != nil })
      value.knownProfileDetails = known.isEmpty ? nil : known
      value.followers = Self.merge(
        patch.followers, old: old.followers, field: "followers", order: order, orders: &orders)
      value.following = Self.merge(
        patch.following, old: old.following, field: "following", order: order, orders: &orders)
      value.posts = Self.merge(
        patch.posts, old: old.posts, field: "posts", order: order, orders: &orders)
      value.visibility = Self.merge(
        patch.visibility, old: old.visibility, field: "visibility", order: order, orders: &orders)
      if value != old { value.contentRevision = try nextRevision() }
      // An ID-only or partial user stub does not make the full profile fresh.
      if case .value = patch.name, case .value = patch.username {
        value.fetchedAt = Self.merge(
          .value(patch.fetchedAt), old: old.fetchedAt, field: "fetchedAt", order: order,
          orders: &orders)
      }
      current.value = value
      current.fieldOrders = orders
      partition.users[patch.id] = current
    }
    let existing = partitions[account]
    var conversationMutes: [PostIdentity: Bool] = [:]
    for patch in delta.postViewers {
      guard case .value(let muted) = patch.conversationMuted,
        let conversation = (partition.posts[patch.post] ?? existing?.posts[patch.post])?.value
          .conversation
      else { continue }
      conversationMutes[conversation] = (conversationMutes[conversation] ?? false) || muted
    }
    var muteMergedPosts: Set<PostIdentity> = []
    if !conversationMutes.isEmpty {
      muteMergedPosts.reserveCapacity(delta.postViewers.count)
    }
    for var patch in delta.postViewers {
      if !conversationMutes.isEmpty,
        let conversation = (partition.posts[patch.post] ?? existing?.posts[patch.post])?.value
          .conversation,
        let muted = conversationMutes[conversation]
      {
        patch.conversationMuted = .value(muted)
        muteMergedPosts.insert(patch.post)
      }
      var current =
        partition.viewers[patch.post] ?? existing?.viewers[patch.post]
        ?? Versioned(value: ViewerState(account: account))
      let old = current.value
      for (key, patch) in patch.fields {
        current.value.fields[key] = Self.merge(
          patch, old: old.fields[key], field: key.rawValue, order: order,
          orders: &current.fieldOrders)
      }
      let oldMuteOrder = current.muteObservation
      let oldUnscopedMuteOrder = current.fieldOrders["conversationMuted"]
      Self.mergeMute(
        patch.conversationMuted, into: &current, observation: muteObservation, order: order)
      current.value.visibility = Self.merge(
        patch.visibility, old: old.visibility, field: "visibility", order: order,
        orders: &current.fieldOrders)
      if current.value != old || current.muteObservation != oldMuteOrder
        || current.fieldOrders["conversationMuted"] != oldUnscopedMuteOrder
      {
        current.value.revision = try nextRevision()
      }
      partition.viewers[patch.post] = current
    }
    // A server conversation flag applies to every known member of that conversation.
    // Field orders still reject a read that started before a newer update.
    if !conversationMutes.isEmpty {
      var stagedByConversation: [PostIdentity: [PostIdentity]] = [:]
      for (id, post) in partition.posts where !muteMergedPosts.contains(id) {
        if let conversation = post.value.conversation, conversationMutes[conversation] != nil {
          stagedByConversation[conversation, default: []].append(id)
        }
      }
      for (conversation, muted) in conversationMutes {
        let committed = existing?.postsByConversation[conversation]
        if let committed {
          for id in committed where !muteMergedPosts.contains(id) {
            // A staged record may have moved the post to another conversation.
            guard
              (partition.posts[id] ?? existing?.posts[id])?.value.conversation == conversation
            else { continue }
            try Self.propagateMute(
              muted, to: id, account: account, committedViewer: existing?.viewers[id],
              stagedViewers: &partition.viewers, observation: muteObservation, order: order,
              nextRevision: nextRevision)
          }
        }
        if let staged = stagedByConversation[conversation] {
          for id in staged where committed?.contains(id) != true {
            try Self.propagateMute(
              muted, to: id, account: account, committedViewer: existing?.viewers[id],
              stagedViewers: &partition.viewers, observation: muteObservation, order: order,
              nextRevision: nextRevision)
          }
        }
      }
    }
    for patch in delta.relationships {
      var current =
        partition.relationships[patch.user] ?? partitions[account]?.relationships[patch.user]
        ?? Versioned(value: UserRelationship(account: account, user: patch.user))
      let old = current.value
      for (key, patch) in patch.fields {
        // A partial user object cannot erase a known relationship. HTTP initiation order,
        // shared by coalesced consumers, also protects a newer independent confirmation.
        guard case .value(let value) = patch else { continue }
        if let observation = muteObservation {
          if let installed = current.relationshipObservations[key],
            installed.owner == observation.owner
          {
            guard installed.clock == observation.clock, observation.sequence >= installed.sequence
            else { continue }
          }
          current.relationshipObservations[key] = observation
          current.value.fields[key] = value
          current.fieldOrders[key.rawValue] = max(order, current.fieldOrders[key.rawValue] ?? 0)
          continue
        } else if current.relationshipObservations[key] != nil {
          continue
        }
        current.value.fields[key] = Self.merge(
          patch, old: old.fields[key], field: key.rawValue, order: order,
          orders: &current.fieldOrders)
      }
      if current.value != old { current.value.revision = try nextRevision() }
      if patch.fields.values.contains(where: { if case .missing = $0 { false } else { true } }) {
        current.value.fetchedAt = Self.merge(
          .value(patch.fetchedAt), old: old.fetchedAt, field: "fetchedAt", order: order,
          orders: &current.fieldOrders)
      }
      partition.relationships[patch.user] = current
    }
    // Existing bodies were scrubbed when the deletion was confirmed. Recheck only touched
    // records and directly indexed wrappers, never unrelated posts from the entire partition.
    let protected = confirmed.union(deleted)
    let touched = Set(partition.posts.keys).union(partition.viewers.keys)
    let originals = deleted.union(touched.filter { protected.contains($0) })
    for id in originals {
      guard var current = partition.posts[id] ?? partitions[account]?.posts[id] else { continue }
      var record = PostRecord(id: id)
      record.contentRevision = current.value.contentRevision
      if record != current.value { record.contentRevision = try nextRevision() }
      current.value = record
      partition.posts[id] = current
      var viewer =
        partition.viewers[id] ?? partitions[account]?.viewers[id]
        ?? Versioned(value: ViewerState(account: account))
      var state = ViewerState(account: account)
      state.visibility = .unavailable("deleted")
      state.revision = viewer.value.revision
      if state != viewer.value { state.revision = try nextRevision() }
      viewer.value = state
      partition.viewers[id] = viewer
    }
    var wrappers = Set(
      partition.posts.compactMap { id, row in
        row.value.repost?.identity.map { protected.contains($0) } == true ? id : nil
      })
    for original in deleted {
      wrappers.formUnion(partitions[account]?.repostedBy[original] ?? [])
    }
    for id in wrappers {
      guard var current = partition.posts[id] ?? partitions[account]?.posts[id],
        current.value.repost?.identity.map({ protected.contains($0) }) == true
      else { continue }
      var record = current.value.withoutRepostedContent()
      if record != current.value { record.contentRevision = try nextRevision() }
      current.value = record
      partition.posts[id] = current
    }
    let posts = Set(partition.posts.keys).union(partition.viewers.keys).filter { id in
      partition.posts[id].map { $0.value != partitions[account]?.posts[id]?.value } == true
        || partition.viewers[id].map { $0.value != partitions[account]?.viewers[id]?.value } == true
    }
    let users = Set(partition.users.keys).union(partition.relationships.keys).filter { id in
      partition.users[id].map { $0.value != partitions[account]?.users[id]?.value } == true
        || partition.relationships[id].map {
          $0.value != partitions[account]?.relationships[id]?.value
        } == true
    }
    return Prepared(
      store: identity, account: account, expectedRevision: self.revision, revision: revision,
      partition: partition, changedPosts: Set(posts), changedUsers: Set(users))
  }

  /// No await or fallible operation separates preparation and commit inside TimelineStore.
  mutating func commit(_ prepared: Prepared) {
    precondition(prepared.store == identity && prepared.expectedRevision == revision)
    let account = prepared.account
    for (id, value) in prepared.partition.posts {
      let old = partitions[account]?.posts[id]?.value.repost?.identity
      let new = value.value.repost?.identity
      if old != new {
        if let old {
          partitions[account]?.repostedBy[old]?.remove(id)
          if partitions[account]?.repostedBy[old]?.isEmpty == true {
            partitions[account]?.repostedBy.removeValue(forKey: old)
          }
        }
        if let new {
          partitions[account, default: Partition()].repostedBy[new, default: []].insert(id)
        }
      }
      let oldConversation = partitions[account]?.posts[id]?.value.conversation
      let newConversation = value.value.conversation
      if oldConversation != newConversation {
        if let oldConversation { removeConversationMember(id, oldConversation, account: account) }
        if let newConversation {
          partitions[account, default: Partition()]
            .postsByConversation[newConversation, default: []].insert(id)
        }
      }
      partitions[account, default: Partition()].posts[id] = value
    }
    for (id, value) in prepared.partition.users {
      partitions[account, default: Partition()].users[id] = value
    }
    for (id, value) in prepared.partition.viewers {
      partitions[account, default: Partition()].viewers[id] = value
    }
    for (id, value) in prepared.partition.relationships {
      partitions[account, default: Partition()].relationships[id] = value
    }
    for id in Set(prepared.partition.posts.keys).union(prepared.partition.viewers.keys)
    where partitions[account]?.pinnedPosts[id] == nil {
      partitions[account, default: Partition()].recentPosts.touch(id)
    }
    for id in Set(prepared.partition.users.keys).union(prepared.partition.relationships.keys)
    where partitions[account]?.pinnedUsers[id] == nil {
      partitions[account, default: Partition()].recentUsers.touch(id)
    }
    revision = prepared.revision
  }

  @discardableResult mutating func apply(
    _ delta: EntityDelta, account: AccountID, order: UInt64, observation: RequestObservation? = nil
  ) throws -> Prepared {
    let prepared = try prepare(delta, account: account, order: order, muteObservation: observation)
    commit(prepared)
    return prepared
  }

  func post(account: AccountID, id: PostIdentity, prepared: Prepared) -> PostRecord? {
    precondition(prepared.account == account && prepared.store == identity)
    return prepared.partition.posts[id]?.value ?? partitions[account]?.posts[id]?.value
  }

  func user(account: AccountID, id: UserIdentity, prepared: Prepared? = nil) -> UserRecord? {
    prepared?.partition.users[id]?.value ?? partitions[account]?.users[id]?.value
  }

  func user(account: AccountID, username: String, prepared: Prepared? = nil) -> UserRecord? {
    let name = username.lowercased()
    if let user = prepared?.partition.users.values.first(where: {
      $0.value.username?.lowercased() == name
    }) {
      return user.value
    }
    return partitions[account]?.users.values.first {
      let value = prepared?.partition.users[$0.value.id]?.value ?? $0.value
      return value.username?.lowercased() == name
    }.map { prepared?.partition.users[$0.value.id]?.value ?? $0.value }
  }

  func projection(account: AccountID, id: PostIdentity) -> PostProjection? {
    guard let stored = partitions[account]?.posts[id] else { return nil }
    let viewer = partitions[account]?.viewers[id]?.value ?? ViewerState(account: account)
    var result = PostProjection(
      post: stored.value, viewer: viewer,
      version: PostProjectionVersion(
        store: identity, revision: max(stored.value.contentRevision, viewer.revision)))
    if let observation = partitions[account]?.viewers[id]?.muteObservation {
      result.conversationMuteReadVersion = PostProjectionVersion(
        store: observation.clock, revision: observation.sequence)
    } else if let order = partitions[account]?.viewers[id]?.fieldOrders["conversationMuted"],
      order > 0
    {
      result.conversationMuteReadVersion = PostProjectionVersion(store: identity, revision: order)
    }
    return result
  }

  func posts(account: AccountID, ids: Set<PostIdentity>? = nil) -> [PostIdentity: PostProjection] {
    let keys = ids ?? Set(partitions[account]?.posts.keys.map { $0 } ?? [])
    return Dictionary(
      uniqueKeysWithValues: keys.compactMap { id in
        projection(account: account, id: id).map { (id, $0) }
      })
  }

  func post(account: AccountID, id: PostIdentity) -> PostRecord? {
    partitions[account]?.posts[id]?.value
  }
  func users(account: AccountID, ids: Set<UserIdentity>? = nil) -> [UserIdentity: UserRecord] {
    guard let ids else { return partitions[account]?.users.mapValues(\.value) ?? [:] }
    return Dictionary(
      uniqueKeysWithValues: ids.compactMap { id in
        (partitions[account]?.users[id]?.value).map { (id, $0) }
      })
  }
  func relationships(account: AccountID, ids: Set<UserIdentity>? = nil)
    -> [UserIdentity: UserRelationship]
  {
    guard let ids else { return partitions[account]?.relationships.mapValues(\.value) ?? [:] }
    return Dictionary(
      uniqueKeysWithValues: ids.compactMap { id in
        (partitions[account]?.relationships[id]?.value).map { (id, $0) }
      })
  }
  func relationship(account: AccountID, user: UserIdentity) -> UserRelationship? {
    partitions[account]?.relationships[user]?.value
  }

  var currentRevision: UInt64 { revision }

  func relationshipFieldOrders(account: AccountID, user: UserIdentity)
    -> [RelationshipField: UInt64]
  {
    guard let orders = partitions[account]?.relationships[user]?.fieldOrders else { return [:] }
    var result: [RelationshipField: UInt64] = [:]
    for field in RelationshipField.allCases {
      if let order = orders[field.rawValue] {
        result[field] = order
      }
    }
    return result
  }
  func reposts(account: AccountID, original: PostIdentity) -> Set<PostIdentity> {
    partitions[account]?.repostedBy[original] ?? []
  }

  mutating func retain(
    _ references: TimelineEntityReferences?, binding: UUID, account: AccountID
  ) {
    let old = partitions[account]?.bindings[binding]
    let posts = references?.posts ?? []
    let users = references?.users ?? []
    for id in posts.subtracting(old?.posts ?? []) {
      partitions[account, default: Partition()].pinnedPosts[id, default: 0] += 1
      partitions[account]?.recentPosts.remove(id)
    }
    for id in (old?.posts ?? []).subtracting(posts) {
      if let count = partitions[account]?.pinnedPosts[id], count > 1 {
        partitions[account]?.pinnedPosts[id] = count - 1
      } else {
        partitions[account]?.pinnedPosts.removeValue(forKey: id)
        if partitions[account]?.posts[id] != nil || partitions[account]?.viewers[id] != nil {
          partitions[account]?.recentPosts.touch(id)
        }
      }
    }
    for id in users.subtracting(old?.users ?? []) {
      partitions[account, default: Partition()].pinnedUsers[id, default: 0] += 1
      partitions[account]?.recentUsers.remove(id)
    }
    for id in (old?.users ?? []).subtracting(users) {
      if let count = partitions[account]?.pinnedUsers[id], count > 1 {
        partitions[account]?.pinnedUsers[id] = count - 1
      } else {
        partitions[account]?.pinnedUsers.removeValue(forKey: id)
        if partitions[account]?.users[id] != nil || partitions[account]?.relationships[id] != nil {
          partitions[account]?.recentUsers.touch(id)
        }
      }
    }
    partitions[account, default: Partition()].bindings[binding] = references
  }

  /// Called only after every affected page has pinned its new reachable closure.
  mutating func prune(account: AccountID) {
    while (partitions[account]?.recentPosts.count ?? 0) > retention.unreferencedPosts {
      guard let id = partitions[account]?.recentPosts.popOldest() else { break }
      if let original = partitions[account]?.posts[id]?.value.repost?.identity {
        partitions[account]?.repostedBy[original]?.remove(id)
        if partitions[account]?.repostedBy[original]?.isEmpty == true {
          partitions[account]?.repostedBy.removeValue(forKey: original)
        }
      }
      if let conversation = partitions[account]?.posts[id]?.value.conversation {
        removeConversationMember(id, conversation, account: account)
      }
      partitions[account]?.posts.removeValue(forKey: id)
      partitions[account]?.viewers.removeValue(forKey: id)
    }
    while (partitions[account]?.recentUsers.count ?? 0) > retention.unreferencedUsers {
      guard let id = partitions[account]?.recentUsers.popOldest() else { break }
      partitions[account]?.users.removeValue(forKey: id)
      partitions[account]?.relationships.removeValue(forKey: id)
    }
  }

  private mutating func removeConversationMember(
    _ id: PostIdentity, _ conversation: PostIdentity, account: AccountID
  ) {
    partitions[account]?.postsByConversation[conversation]?.remove(id)
    if partitions[account]?.postsByConversation[conversation]?.isEmpty == true {
      partitions[account]?.postsByConversation.removeValue(forKey: conversation)
    }
  }

  func retainedCounts(account: AccountID) -> (
    posts: Int, viewers: Int, users: Int, relationships: Int
  ) {
    (
      partitions[account]?.posts.count ?? 0, partitions[account]?.viewers.count ?? 0,
      partitions[account]?.users.count ?? 0, partitions[account]?.relationships.count ?? 0
    )
  }

  mutating func remove(account: AccountID) { partitions.removeValue(forKey: account) }
}
