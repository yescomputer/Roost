import RoostDomain
import RoostIdentity

/// Runs inside TimelinePresentation.prepare. Scope comes from original placements, before
/// global rules can remove the focal row. Entry/child identities never come from post IDs.
nonisolated struct KeywordTimelineProjection {
  private struct Placement: Hashable {
    let entry: EntryIdentity
    let child: String
  }
  let rows: [TimelineEntryRow]
  let hasFilteredReplies: Bool

  init(
    _ input: [TimelineEntryRow], snapshot: TimelineSnapshot,
    feed: KeywordMatcher, replies: KeywordMatcher
  ) throws {
    let kind = snapshot.binding.query.timeline
    if kind == .editHistory {
      rows = input
      hasFilteredReplies = false
      return
    }
    let matcher = kind == .post || kind == .hiddenReplies ? replies : feed
    let scoped = kind == .post || kind == .hiddenReplies
    // Without keywords every row stays as it is; only a detail page still asks whether other
    // rules removed one of its replies.
    if matcher.isEmpty {
      rows = input
      let replies = scoped ? Self.replyPlacements(snapshot) : []
      hasFilteredReplies = !replies.isEmpty && !replies.isSubset(of: Self.placements(input))
      return
    }
    let replyPlacements = Self.replyPlacements(snapshot)
    var result: [TimelineEntryRow] = []
    for row in input {
      try Task.checkCancellation()
      let children = row.children.compactMap { child -> TimelineChildRow? in
        guard !scoped || replyPlacements.contains(Placement(entry: row.id, child: child.id))
        else { return child }
        return TimelineProjector.filter(child, keywords: matcher)
      }
      guard children.count != row.children.count else {
        result.append(row)
        continue
      }
      guard !children.isEmpty else { continue }
      let visible = Set(children.map(\.id))
      var pending = false
      var gaps: Set<String> = []
      for child in row.children {
        if row.windowGaps.contains(child.id) { pending = true }
        if pending, visible.contains(child.id) {
          gaps.insert(child.id)
          pending = false
        }
      }
      result.append(
        TimelineEntryRow(
          id: row.id, pinned: row.pinned, children: children,
          occurrences: row.occurrences.filter { visible.contains($0.childID ?? row.id.entryID) },
          unread: row.unread, purpose: row.purpose, preservesContext: row.preservesContext,
          windowGaps: gaps, notificationSources: row.notificationSources))
    }
    rows = result
    hasFilteredReplies = !replyPlacements.isSubset(of: Self.placements(result))
  }

  private static func placements(_ rows: [TimelineEntryRow]) -> Set<Placement> {
    Set(rows.flatMap { row in row.children.map { Placement(entry: row.id, child: $0.id) } })
  }

  private static func replyPlacements(_ snapshot: TimelineSnapshot) -> Set<Placement> {
    let query = snapshot.binding.query
    guard query.timeline == .post || query.timeline == .hiddenReplies else { return [] }
    let items: [(Placement, TimelineItemContent)] = snapshot.state.entries.flatMap { entry in
      switch entry.content {
      case .item(let item): return [(Placement(entry: entry.id, child: entry.id.entryID), item)]
      case .module(let children):
        return children.map { (Placement(entry: entry.id, child: $0.id), $0.content) }
      }
    }
    if query.timeline == .hiddenReplies {
      return Set(
        items.compactMap { placement, item in
          if case .post = item { placement } else { nil }
        })
    }
    guard
      let focal = items.firstIndex(where: {
        if case .post(let reference, nil) = $0.1 {
          return reference.identity?.postID == query.owner
        }
        return false
      })
    else {
      // Partial detail snapshots cannot establish a reply boundary. Keep their context.
      return []
    }
    // Normally ancestors precede the focal and survive TimelineWindow.contextEntries. Also
    // protect known ancestors if the server repeats one later, independently of pin metadata.
    var ancestors: Set<PostIdentity> = []
    var parent = query.owner.map { PostIdentity(postID: $0) }
    while let id = parent, ancestors.insert(id).inserted {
      parent = snapshot.posts[id]?.post.replyTo
    }
    for (_, item) in items.prefix(focal) {
      if case .post(let reference, let repost) = item,
        let id = (repost?.original ?? reference).identity
      {
        ancestors.insert(id)
      }
    }
    return Set(
      items.dropFirst(focal + 1).compactMap { placement, item in
        guard case .post(let reference, let repost) = item,
          let id = (repost?.original ?? reference).identity, !ancestors.contains(id)
        else { return nil }
        return placement
      })
  }
}
