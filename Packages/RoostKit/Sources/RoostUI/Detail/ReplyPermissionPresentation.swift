import RoostDomain
import SwiftUI

struct PostManagementPresentation {
  /// What the page can change: pinning, who can reply (first posts only) and disclosures.
  var pins = true
  var replies = true
  var disclosures = true
  let open: (PostManagementRequest) -> Void
  /// Named after its only section when the post offers no other.
  func title(isRoot: Bool) -> String {
    disclosures && !pins && !(replies && isRoot)
      ? String(localized: "Content disclosure") : String(localized: "Post management")
  }
}
struct PostManagementRequest: Identifiable {
  let target: PostManagementTarget
  let isRoot: Bool
  var id: PostManagementTarget { target }
}
