import RoostDomain
import RoostIdentity

nonisolated enum TimelineContinuation {
  /// Automatic bottom pagination stops after two consecutive no-content server pages; the manual
  /// continuation button remains available until the store exhausts the direction. X sometimes
  /// returns one cursor-only page in the middle of a list and content again on the next, so a
  /// single such page does not interrupt reading.
  static let automaticAppendNoContentLimit = 2

  static func hasMore(in state: TimelineState?) -> Bool {
    guard let state, state.cursors[.bottom]?.token.isEmpty == false,
      state.loads[.append] != .exhausted
    else { return false }
    // A bottom token alone does not establish another page. Use the unfiltered response:
    // filters may hide real results, and those pages must still be able to continue.
    func hasContent(_ item: TimelineItemContent) -> Bool {
      switch item {
      case .cursor(.top, _), .cursor(.bottom, _): false
      case .list(let list) where state.query.timeline == .list && list.id == state.query.owner:
        false
      case .label(let text): !text.isEmpty
      default: true
      }
    }
    return state.entries.contains { entry in
      switch entry.content {
      case .item(let item): hasContent(item)
      case .module(let items): items.contains { hasContent($0.content) }
      }
    }
  }

  static func canAutomaticallyAppend(in state: TimelineState?) -> Bool {
    guard let state,
      (state.noContentPages[.append] ?? 0) < automaticAppendNoContentLimit,
      state.loads[.append] == nil || state.loads[.append] == .idle
    else { return false }
    return hasMore(in: state)
  }
}

/// Only a complete, fresh successful read can establish an empty list. Hidden or
/// unavailable content and unfinished pagination must not become a zero-member claim.
nonisolated enum ListTimelineEmptyState: Equatable, Sendable {
  case addMembers, noPosts, filtered

  static func resolve(
    list: ListSummary, owner: AccountRef, fresh: Bool, loading: Bool, failed: Bool,
    incomplete: Bool, visiblePosts: Bool, responsePosts: Bool, otherContent: Bool,
    canManage: Bool
  ) -> Self? {
    guard fresh, !loading, !failed, !incomplete, !visiblePosts else { return nil }
    if responsePosts { return .filtered }
    guard !otherContent else { return nil }
    if canManage, list.ownerID == owner.id.userID, list.memberCount == 0 { return .addMembers }
    return .noPosts
  }
}

nonisolated enum ListPeopleEmptyState: Equatable {
  case noMembers, noMatchingMembers, noPeople, notLoaded

  static func resolve(
    memberDirectory: Bool, searched: Bool, state: TimelineState?, knownEmptyMembers: Bool
  ) -> Self {
    let empty =
      state?.entries.allSatisfy {
        // URT retains top/bottom cursor entries even after TimelineTerminateTimeline.
        // A gap or any unknown content still prevents a claim that there are no members.
        switch $0.content {
        case .item(.cursor(.top, _)), .item(.cursor(.bottom, _)): true
        default: false
        }
      } == true
    let complete = state?.loads[.append] == .exhausted || state?.cursors[.bottom] == nil
    let unsettled =
      state?.loads.values.contains {
        if case .loading = $0 { return true }
        if case .failed = $0 { return true }
        return false
      } == true
    return resolve(
      memberDirectory: memberDirectory, searched: searched,
      fresh: state?.lastRefresh?.issues.isEmpty == true && !unsettled,
      complete: complete, responseEmpty: empty, knownEmptyMembers: knownEmptyMembers)
  }

  static func resolve(
    memberDirectory: Bool, searched: Bool, fresh: Bool, complete: Bool,
    responseEmpty: Bool, knownEmptyMembers: Bool
  ) -> Self {
    guard memberDirectory else { return .noPeople }
    if searched { return .noMatchingMembers }
    if fresh, complete, responseEmpty, knownEmptyMembers { return .noMembers }
    return .notLoaded
  }
}

/// Reply counts do not prove that the viewer can read replies. Explain only a fresh,
/// completed page with a known focal post and no visible descendants; ancestors are context.
nonisolated enum DetailRepliesEmptyState: Equatable, Sendable {
  case noReplies, filtered, notReturned, partial

  /// The detail graph depends only on projected rows. Keep just the possible outcomes and
  /// the filtered IDs whose manual reveal would make an empty-state message incorrect.
  nonisolated struct Facts: Equatable, Sendable {
    private nonisolated struct Outcome: Equatable, Sendable {
      var blockers: Set<String> = []
      var completed: DetailRepliesEmptyState
    }

    private var regular: Outcome?
    private var hidingReplies: Outcome?
    var canBeEmpty: Bool { regular != nil || hidingReplies != nil }

    init(focal: PostIdentity, rows: [TimelineEntryRow]) {
      var posts: [PostRowModel] = []
      posts.reserveCapacity(rows.count)
      for row in rows {
        for child in row.children {
          if case .post(let post) = child.content { posts.append(post) }
        }
      }
      self.init(focal: focal, posts: posts)
    }

    init(focal: PostIdentity, posts: [PostRowModel]) {
      guard let index = posts.firstIndex(where: { $0.id == focal }), posts[index].available else {
        return
      }
      let focus = posts[index]
      var ancestors: Set<PostIdentity> = [focal]
      if var parent = focus.replyTo {
        // Duplicate placements use the last record for each ancestor, but the first focal
        // placement determines the initial link and the displayed reply count.
        var parents: [PostIdentity: PostIdentity] = [:]
        for post in posts {
          if let id = post.id { parents[id] = post.replyTo }
        }
        while ancestors.insert(parent).inserted, let next = parents[parent] { parent = next }
      }

      // Filtering proves that everything before the focal post is context, even when a
      // parent link is missing. Its flag can change while the visible rows stay identical.
      func scan() -> Outcome? {
        var result = Outcome(completed: focus.counts[.replies] == 0 ? .noReplies : .notReturned)
        for post in posts {
          guard let id = post.id, !ancestors.contains(id) else { continue }
          if !post.available {
            result.completed = .notReturned
          } else {
            // A visible reply or a disconnected post without a parent rules out an empty state.
            guard post.filtered != nil, post.replyTo != nil else { return nil }
            result.blockers.insert(id.postID)
          }
        }
        return result
      }
      regular = scan()
      let previousCount = ancestors.count
      for post in posts[..<index] {
        if let id = post.id { ancestors.insert(id) }
      }
      hidingReplies = previousCount == ancestors.count ? regular : scan()
      guard canBeEmpty, posts.contains(where: { $0.replyTo == focal }) else { return }

      // Only descendants reached through the focal post prove hidden replies. Preserve
      // encounter order for duplicate IDs and break cycles, including through unavailable posts.
      var children: [PostIdentity: [PostRowModel]] = [:]
      for post in posts {
        if let parent = post.replyTo { children[parent, default: []].append(post) }
      }
      var queue = [focal]
      var visited: Set<PostIdentity> = [focal]
      var offset = 0
      while offset < queue.count {
        for post in children[queue[offset]] ?? [] {
          guard let id = post.id, visited.insert(id).inserted else { continue }
          queue.append(id)
          guard post.available else { continue }
          guard post.filtered != nil else {
            regular = nil
            hidingReplies = nil
            return
          }
          regular?.blockers.insert(id.postID)
          hidingReplies?.blockers.insert(id.postID)
          regular?.completed = .filtered
        }
        offset += 1
      }
    }

    func resolve(
      fresh: Bool, loading: Bool, failed: Bool, incomplete: Bool,
      revealed: Set<String>, hiddenReplies: Bool = false
    ) -> DetailRepliesEmptyState? {
      guard fresh, !loading, !failed, let outcome = hiddenReplies ? hidingReplies : regular,
        outcome.blockers.isDisjoint(with: revealed)
      else { return nil }
      if hiddenReplies || outcome.completed == .filtered { return .filtered }
      return incomplete ? .partial : outcome.completed
    }
  }

  static func hasMore(in state: TimelineState?) -> Bool {
    guard let state else { return true }
    if state.earlierWindow != nil || state.laterWindow != nil { return true }
    return state.cursors.keys.contains { cursor in
      switch cursor {
      case .top: false
      case .unknown: true
      case .bottom: state.loads[.append] != .exhausted
      case .gap(let id): state.loads[.middle(id)] != .exhausted
      case .showMore(let id): state.loads[.module(id)] != .exhausted
      }
    }
  }

  static func resolve(
    focal: PostIdentity, posts: [PostRowModel], fresh: Bool, loading: Bool, failed: Bool,
    incomplete: Bool, revealed: Set<String>, hiddenReplies: Bool = false
  ) -> Self? {
    guard fresh, !loading, !failed else { return nil }
    return Facts(focal: focal, posts: posts).resolve(
      fresh: fresh, loading: loading, failed: failed, incomplete: incomplete,
      revealed: revealed, hiddenReplies: hiddenReplies)
  }
}
