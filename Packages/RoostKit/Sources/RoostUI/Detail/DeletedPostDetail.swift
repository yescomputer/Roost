import SwiftUI

/// A confirmed local deletion remains meaningful even when X's tombstone has no identity.
/// The navigation bar's back button leaves the page.
struct DeletedPostDetail: View {
  var body: some View {
    PageState(empty: Text("You deleted this post"), systemImage: "text.badge.xmark")
      .accessibilityIdentifier("post-detail")
  }
}
