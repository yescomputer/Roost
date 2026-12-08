import RoostDomain
import RoostIdentity

/// Collapses posts and replies authored or reposted by handles listed on hardlabor.ai behind a
/// revealable FilterNotice while leaving explicit local rules and edit history untouched.
nonisolated struct HardLaborTimelineProjection {
  let rows: [TimelineEntryRow]

  init(_ input: [TimelineEntryRow], query: QueryIdentity, matcher: HardLaborHandleMatcher) throws {
    guard !matcher.isEmpty, query.timeline != .editHistory else {
      rows = input
      return
    }
    var result: [TimelineEntryRow] = []
    result.reserveCapacity(input.count)
    for row in input {
      try Task.checkCancellation()
      var changed = false
      let children = row.children.map { child -> TimelineChildRow in
        guard case .post(var post) = child.content, post.available, post.filtered == nil,
          let matched = Self.matchedHandle(for: post, matcher: matcher)
        else { return child }
        changed = true
        post.filtered = FilterNotice(
          rule: HardLaborFilterList.sourceID,
          source: HardLaborFilterList.sourceID,
          summary: "hard-labor (@\(matched))")
        return TimelineChildRow(id: child.id, content: .post(post))
      }
      guard changed else {
        result.append(row)
        continue
      }
      result.append(
        TimelineEntryRow(
          id: row.id, pinned: row.pinned, children: children, occurrences: row.occurrences,
          unread: row.unread, purpose: row.purpose, moduleTitle: row.moduleTitle,
          connectsPeople: row.connectsPeople, preservesContext: row.preservesContext,
          windowGaps: row.windowGaps, notificationSources: row.notificationSources,
          focalChildID: row.focalChildID))
    }
    rows = result
  }

  private static func matchedHandle(
    for post: PostRowModel, matcher: HardLaborHandleMatcher
  ) -> String? {
    if let matched = matcher.matchedHandle(post.author?.username) {
      return matched
    }
    if let reposter = post.repostedBy, reposter.hasPrefix("@"),
      let matched = matcher.matchedHandle(reposter)
    {
      return matched
    }
    return nil
  }
}
