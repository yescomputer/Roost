import Foundation
import RoostDomain
import RoostIdentity

/// Client-side ordering for a profile's loaded posts without fabricating unverified remote
/// query parameters. `.latest` preserves exact server timeline order; `.popular` keeps the
/// profile owner header and pinned posts at the top and sorts remaining loaded posts by
/// engagement while breaking ties stably by original position.
nonisolated enum ProfilePostSorting {
  static func engagementScore(of post: PostRowModel) -> Int {
    (post.counts[.likes] ?? 0) + (post.counts[.reposts] ?? 0) + (post.counts[.replies] ?? 0)
      + (post.counts[.quotes] ?? 0)
  }

  static func orderedRows(
    _ rows: [TimelineEntryRow], sort: ProfileTimelineSort, timeline: TimelineKind,
    owner: String?
  ) -> [TimelineEntryRow] {
    guard sort == .popular, [TimelineKind.user, .userName].contains(timeline), rows.count > 1
    else {
      return rows
    }
    var headers: [TimelineEntryRow] = []
    var pinnedPosts: [TimelineEntryRow] = []
    var sortablePosts: [(index: Int, score: Int, row: TimelineEntryRow)] = []
    var trailingNonPosts: [TimelineEntryRow] = []

    for (index, row) in rows.enumerated() {
      if isOwnerHeader(row, timeline: timeline, owner: owner) {
        headers.append(row)
        continue
      }
      let postScores = row.children.compactMap { child -> Int? in
        guard case .post(let post) = child.content else { return nil }
        return engagementScore(of: post)
      }
      guard let maxScore = postScores.max() else {
        trailingNonPosts.append(row)
        continue
      }
      if row.pinned {
        pinnedPosts.append(row)
      } else {
        sortablePosts.append((index: index, score: maxScore, row: row))
      }
    }

    sortablePosts.sort { lhs, rhs in
      if lhs.score != rhs.score { return lhs.score > rhs.score }
      return lhs.index < rhs.index
    }

    return headers + pinnedPosts + sortablePosts.map(\.row) + trailingNonPosts
  }

  private static func isOwnerHeader(
    _ row: TimelineEntryRow, timeline: TimelineKind, owner: String?
  ) -> Bool {
    guard let owner else { return false }
    return row.children.contains { child in
      guard case .user(let user) = child.content else { return false }
      switch timeline {
      case .user: return user.id.userID == owner
      case .userName: return user.username?.lowercased() == owner.lowercased()
      default: return false
      }
    }
  }
}
