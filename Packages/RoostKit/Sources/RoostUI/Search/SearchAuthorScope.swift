import RoostDomain
import RoostIdentity
import RoostMedia
import SwiftUI

/// The author a search from a profile is limited to, beside the search field: the account's
/// picture and username in a capsule the person can remove, which widens the search to all of X.
/// Before keywords are typed, `showAll` searches every post of the author.
struct SearchAuthorScope: View {
  private static let pictureSize: CGFloat = 22
  let author: SearchAuthor
  let owner: AccountRef
  let images: any ImageLoading
  let environment: MediaEnvironment
  let remove: () -> Void
  let showAll: (() -> Void)?

  var body: some View {
    HStack(spacing: ReadingStyle.columnSpacing) {
      capsule
      Spacer(minLength: 0)
      if let showAll {
        PageStatusBarButton(
          "Show all posts", identifier: "search-author-all-posts", action: showAll
        )
        .transition(.opacity)
      }
    }
    .readingColumn()
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("search-author-scope")
  }

  private var capsule: some View {
    HStack(spacing: ReadingStyle.inlineGap) {
      ReadingAvatar(
        url: author.avatar, owner: owner, images: images, environment: environment,
        diameter: Self.pictureSize
      )
      .accessibilityHidden(true)
      Text("From @\(author.username)")
        .font(.subheadline.weight(.medium)).foregroundStyle(.primary)
        .lineLimit(1)
        .accessibilityLabel(Text("Posts from \(author.name), @\(author.username)"))
      Button(action: remove) {
        Image(systemName: "xmark.circle.fill").font(.subheadline)
          .foregroundStyle(.secondary)
          // A 44 pt target around the small mark; the capsule keeps the mark's own size.
          .frame(width: ReadingStyle.minimumTap, height: ReadingStyle.minimumTap)
          .contentShape(Rectangle())
          .padding(.vertical, -(ReadingStyle.minimumTap - Self.pictureSize) / 2)
          .padding(.horizontal, -ReadingStyle.columnSpacing * 1.5)
      }
      .buttonStyle(.plain)
      .accessibilityLabel(Text("Remove author"))
      .accessibilityIdentifier("search-author-remove")
    }
    .padding(.leading, ReadingStyle.inlineGap)
    .padding(.trailing, ReadingStyle.columnSpacing)
    .padding(.vertical, ReadingStyle.inlineGap)
    .background(.fill.tertiary, in: Capsule())
  }
}

/// Shown before a search from a profile has been submitted, in place of the global Explore,
/// Discover and recent searches page.
struct SearchAuthorIdlePage: View {
  let author: SearchAuthor

  var body: some View {
    PageState(
      empty: Text("Search posts from @\(author.username)"),
      systemImage: "magnifyingglass",
      description: Text("Enter keywords, or show all of this account’s posts.")
    )
    .accessibilityIdentifier("search-author-idle")
  }
}
