import SwiftUI

/// Being offline or a failure that can be retried always keeps the visible status strip. Only
/// the passive note that older saved content is shown can move into the navigation subtitle,
/// and only while the title stays visible.
nonisolated enum ReadingStatusPlacement: Equatable, Sendable {
  case none, bar, savedSubtitle
  static func resolve(
    hasContent: Bool, offline: Bool, saved: Bool, failed: Bool,
    modernNavigation: Bool, titleHidden: Bool
  ) -> Self {
    guard hasContent, offline || saved || failed else { return .none }
    guard modernNavigation, !titleHidden, !failed, !offline else { return .bar }
    return .savedSubtitle
  }
}
