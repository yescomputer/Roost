import SwiftUI

/// A confirmed local deletion remains meaningful even when X's tombstone has no identity.
struct DeletedPostDetail: View {
  @Environment(\.dismiss) private var dismiss
  @Environment(\.postContext.dismissPage) private var dismissPage
  var body: some View {
    VStack {
      ContentUnavailableView("You deleted this post", systemImage: "text.badge.xmark")
        .accessibilityIdentifier("post-detail")
      Button {
        if let dismissPage { dismissPage() } else { dismiss() }
      } label: {
        Text("Back").minimumTapTarget()
      }
      .accessibilityIdentifier("deleted-post-back")
    }.frame(maxWidth: .infinity)
  }
}
