import RoostIdentity
import SwiftUI

/// The same article can occur more than once in a timeline. Content identity alone cannot
/// choose the row whose toolbar initiated the scroll.
nonisolated struct ArticleScrollScope: Sendable, Hashable {
  let owner: AccountRef
  let post: PostIdentity?
  let entry: EntryIdentity?
  let child: String?
}
nonisolated struct ArticleScrollAnchor: Sendable, Hashable {
  let scope: ArticleScrollScope
  let target: ArticleScrollTarget
}
nonisolated struct ArticleNavigation: Equatable {
  let scroll: @MainActor (ArticleScrollAnchor) -> Void
  var contentCoordinateSpace: Namespace.ID? = nil
  var reportBlockFrame: (@MainActor (ArticleScrollScope, String, String, CGRect) -> Void)? = nil
  /// Holds the closures' newest versions across body passes; its identity stands for theirs, as
  /// in `RouteOpener`. Without one, two values never compare equal.
  var owner: AnyObject? = nil

  static func == (lhs: Self, rhs: Self) -> Bool {
    guard let owner = lhs.owner, owner === rhs.owner else { return false }
    return lhs.contentCoordinateSpace == rhs.contentCoordinateSpace
      && (lhs.reportBlockFrame == nil) == (rhs.reportBlockFrame == nil)
  }
}
private struct ArticleNavigationKey: EnvironmentKey {
  static let defaultValue: ArticleNavigation? = nil
}
extension EnvironmentValues {
  var articleNavigation: ArticleNavigation? {
    get { self[ArticleNavigationKey.self] }
    set { self[ArticleNavigationKey.self] = newValue }
  }
}
