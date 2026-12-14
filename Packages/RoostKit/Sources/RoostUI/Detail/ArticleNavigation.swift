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
  /// Holds a page's current article closures on behalf of the environment value. Owned by
  /// `ArticleNavigation` (never strongly by the page's `@State`) so closures capturing the page
  /// do not form a retain cycle while every body pass still hands out an equal value.
  @MainActor final class Forwarder {
    var scroll: @MainActor (ArticleScrollAnchor) -> Void = { _ in }
    var reportBlockFrame: @MainActor (ArticleScrollScope, String, String, CGRect) -> Void = {
      _, _, _, _ in
    }
    var reportBeginningOffset: @MainActor (ArticleScrollScope, String, CGFloat) -> Void = {
      _, _, _ in
    }
  }

  let scroll: @MainActor (ArticleScrollAnchor) -> Void
  var contentCoordinateSpace: Namespace.ID? = nil
  var reportBlockFrame: (@MainActor (ArticleScrollScope, String, String, CGRect) -> Void)? = nil
  var reportBeginningOffset: (@MainActor (ArticleScrollScope, String, CGFloat) -> Void)? = nil
  /// Holds the closures' newest versions across body passes; its identity stands for theirs, as
  /// in `RouteOpener`. Without one, two values never compare equal.
  var owner: AnyObject? = nil

  static func == (lhs: Self, rhs: Self) -> Bool {
    guard let owner = lhs.owner, owner === rhs.owner else { return false }
    return lhs.contentCoordinateSpace == rhs.contentCoordinateSpace
      && (lhs.reportBlockFrame == nil) == (rhs.reportBlockFrame == nil)
      && (lhs.reportBeginningOffset == nil) == (rhs.reportBeginningOffset == nil)
  }
}
nonisolated extension ArticleNavigation {
  init(forwarder: Forwarder, contentCoordinateSpace: Namespace.ID?) {
    self.init(
      scroll: { [weak forwarder] in forwarder?.scroll($0) },
      contentCoordinateSpace: contentCoordinateSpace,
      reportBlockFrame: { [weak forwarder] in
        forwarder?.reportBlockFrame($0, $1, $2, $3)
      },
      reportBeginningOffset: { [weak forwarder] in
        forwarder?.reportBeginningOffset($0, $1, $2)
      },
      owner: forwarder)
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
