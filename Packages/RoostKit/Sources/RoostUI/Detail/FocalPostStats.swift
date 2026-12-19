import RoostDomain
import SwiftUI

/// One count on the focused post's stats line: its number and whether its list opens.
nonisolated struct FocalPostStat: Identifiable, Equatable, Sendable {
  nonisolated enum Kind: String, CaseIterable, Sendable {
    case reposts, quotes, likes, bookmarks
  }
  let kind: Kind
  let value: Int
  /// The list of who reposted, quoted or liked opens from the count; a bookmark count never
  /// does, and a like count only on the account's own post.
  let opensList: Bool
  var id: String {
    switch kind {
    case .reposts: "post-repost-count"
    case .quotes: "post-quote-count"
    case .likes: "post-like-count"
    case .bookmarks: "post-bookmark-count"
    }
  }
  var directory: PostInteractionDirectory? {
    switch kind {
    case .reposts: .reposts
    case .quotes: .quotes
    case .likes: .likes
    case .bookmarks: nil
    }
  }

  /// Reposts, quotes, likes and bookmarks in that order; a count of zero or none is left out,
  /// so a post nobody has touched has no stats line at all.
  static func resolve(
    counts: [Kind: Int], isOwnPost: Bool, directories: Set<PostInteractionDirectory>
  ) -> [FocalPostStat] {
    Kind.allCases.compactMap { kind in
      guard let value = counts[kind], value > 0 else { return nil }
      let opens: Bool =
        switch kind {
        case .reposts: directories.contains(.reposts)
        case .quotes: directories.contains(.quotes)
        case .likes: isOwnPost && directories.contains(.likes)
        case .bookmarks: false
        }
      return FocalPostStat(kind: kind, value: value, opensList: opens)
    }
  }
}

/// The focused post's counts on a line of their own between its time and its action bar (D27's
/// `CountLink` in the post's metadata size): the number in semibold, the noun quiet. The line is
/// one 44 pt target tall, so the counts that open a list need no overhang into the bar's targets.
struct FocalPostStatsLine: View {
  let stats: [FocalPostStat]
  let open: (PostInteractionDirectory) -> Void
  @Environment(\.readingDisplay.typography) private var typography
  var body: some View {
    CountRow {
      ForEach(stats) { stat in
        CountLink(
          value: stat.value, noun: Text(verbatim: Self.noun(stat)),
          action: stat.opensList ? stat.directory.map { directory in { open(directory) } } : nil,
          identifier: stat.id, font: typography.metadata)
      }
    }
    .frame(minHeight: ReadingStyle.minimumTap)
    .accessibilityElement(children: .contain)
  }

  static func noun(_ stat: FocalPostStat) -> String {
    let one = stat.value == 1
    return switch stat.kind {
    case .reposts: one ? String(localized: "Repost (count)") : String(localized: "Reposts")
    case .quotes: one ? String(localized: "Quote (count)") : String(localized: "Quotes")
    case .likes: one ? String(localized: "Like (count)") : String(localized: "Likes")
    case .bookmarks: one ? String(localized: "Bookmark (count)") : String(localized: "Bookmarks")
    }
  }
}
