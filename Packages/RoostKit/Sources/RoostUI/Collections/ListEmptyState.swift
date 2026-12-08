import RoostDomain
import RoostIdentity

nonisolated enum TimelineContinuation {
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
}

/// Only a complete, fresh successful read can establish an empty list. Hidden or
/// unavailable content and unfinished pagination must not become a zero-member claim.
nonisolated enum ListTimelineEmptyState: Equatable {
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
nonisolated enum DetailRepliesEmptyState: Equatable {
  case noReplies, filtered, notReturned, partial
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
    guard fresh, !loading, !failed,
      let focus = posts.first(where: { $0.id == focal }), focus.available
    else { return nil }
    let indexed = posts.reduce(into: [PostIdentity: PostRowModel]()) {
      if let id = $1.id { $0[id] = $1 }
    }
    var ancestors: Set<PostIdentity> = [focal]
    var parent = focus.replyTo
    while let id = parent, ancestors.insert(id).inserted { parent = indexed[id]?.replyTo }
    // A filtered projection has already established the focal placement. Its visible prefix
    // is context even when the response omitted replyTo; pagination cannot undo this proof.
    if hiddenReplies, let index = posts.firstIndex(where: { $0.id == focal }) {
      ancestors.formUnion(posts.prefix(index).compactMap(\.id))
    }
    // A hidden parent can leave a visible nested reply disconnected from the loaded graph.
    if posts.contains(where: {
      $0.available && $0.id.map { !ancestors.contains($0) } == true
        && ($0.filtered == nil || $0.id.map { revealed.contains($0.postID) } == true)
    }) {
      return nil
    }
    // Missing relationship data cannot establish an empty reply section.
    if posts.contains(where: {
      $0.available && $0.id.map { !ancestors.contains($0) } == true && $0.replyTo == nil
    }) {
      return nil
    }
    let children = posts.reduce(into: [PostIdentity: [PostRowModel]]()) {
      if let parent = $1.replyTo { $0[parent, default: []].append($1) }
    }
    var queue = [focal]
    var seen: Set<PostIdentity> = [focal]
    var offset = 0
    var hidden = false
    while offset < queue.count {
      for post in children[queue[offset]] ?? [] {
        guard let id = post.id, seen.insert(id).inserted else { continue }
        queue.append(id)
        guard post.available else { continue }
        if post.filtered != nil && !revealed.contains(id.postID) {
          hidden = true
        } else {
          return nil
        }
      }
      offset += 1
    }
    if hidden || hiddenReplies { return .filtered }
    if incomplete { return .partial }
    let unavailable = posts.contains {
      !$0.available && $0.id.map { !ancestors.contains($0) } == true
    }
    return focus.counts[.replies] == 0 && !unavailable ? .noReplies : .notReturned
  }
}
