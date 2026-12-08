import Foundation
import RoostDomain
import RoostIdentity
import SwiftUI

/// A count over its label. Columns share the row's width equally; at accessibility sizes the
/// count and label sit side by side, one count under another.
struct ProfileCount: View {
  let value: Int
  let label: LocalizedStringKey
  @Environment(\.dynamicTypeSize) private var dynamicType
  static func postsLabel(_ count: Int) -> LocalizedStringKey {
    count == 1 ? "Post (count)" : "Posts"
  }
  var body: some View {
    let layout =
      dynamicType.isAccessibilitySize
      ? AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 6))
      : AnyLayout(VStackLayout(spacing: 2))
    layout {
      ReadingCount(value: value).font(.headline)
      Text(label).font(ReadingStyle.metadata).foregroundStyle(.secondary)
    }
    .frame(minHeight: 44)
    .frame(maxWidth: dynamicType.isAccessibilitySize ? nil : .infinity)
    .contentShape(Rectangle())
  }
}

/// Counts navigate within the viewing account's native, isolated directory.
struct RelationshipCount: View {
  let value: Int
  let user: UserIdentity
  let directory: UserDirectory
  @Environment(\.openRoute) private var openRoute
  private var title: LocalizedStringKey {
    if directory == .following { return "Following" }
    return value == 1 ? "Follower" : "Followers"
  }
  var body: some View {
    Button {
      openRoute?.open(.userDirectory(user, directory))
    } label: {
      ProfileCount(value: value, label: title)
    }
    .buttonStyle(.plain).foregroundStyle(.primary)
    .accessibilityIdentifier("profile-" + directory.rawValue)
  }
}
