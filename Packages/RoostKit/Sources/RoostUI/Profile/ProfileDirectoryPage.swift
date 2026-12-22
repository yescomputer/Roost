import RoostDomain
import RoostIdentity
import SwiftUI

struct ProfileDirectoryPage: View {
  let owner: AccountRef
  let user: UserIdentity
  let reading: ReadingServices
  @State var selection: UserDirectory
  /// Each visited directory keeps its page and reading place; switching back shows it as it was.
  @State private var visited: Set<UserDirectory> = []
  @State private var keyboardSelection = ReadingKeyboardSelection()
  @Environment(\.timelinePageVisible) private var active
  var body: some View {
    ZStack {
      ForEach(UserDirectory.allCases.filter(visited.contains), id: \.self) { shown in
        TimelinePageView(
          query: query(shown), account: owner, reader: reading.reader, images: reading.images,
          environment: reading.network.environment, seen: reading.seen
        )
        .ownsNavigationChrome(false)
        .environment(\.timelinePageVisible, active && selection == shown)
        .opacity(selection == shown ? 1 : 0)
        .allowsHitTesting(selection == shown)
        .accessibilityHidden(selection != shown)
      }
    }
    .stackedTimelineNavigation(query: query(selection), account: owner)
    .environment(\.readingKeyboardSelection, keyboardSelection)
    .onChange(of: selection, initial: true) {
      visited.insert(selection)
      keyboardSelection.select(query(selection), owner: owner)
    }
    .navigationTitle(title)
    .toolbar {
      // Discovery sits in the bar, as it does for lists and communities, and only on the
      // account's own following, where it suggests whom that account might follow.
      if selection == .following, user.userID == owner.id.userID {
        ToolbarItem(placement: .primaryAction) {
          NavigationLink(value: AppRoute.connectPeople) {
            Label("Discover people", systemImage: "person.badge.plus")
          }
          .secondaryToolbarTool()
          .accessibilityIdentifier("following-discover-people")
        }
      }
    }
    // The title names the directory and switches it, as Home's title does.
    .toolbarTitleMenu {
      Picker("People", selection: $selection) {
        Text("Followers").tag(UserDirectory.followers)
        Text("Following").tag(UserDirectory.following)
        Text("Verified followers").tag(UserDirectory.verified)
        Text("Followers you know").tag(UserDirectory.known)
      }.menuItemColors()
    }
  }
  private func query(_ directory: UserDirectory) -> QueryIdentity {
    QueryIdentity(
      account: owner.id, timeline: .userDirectory, owner: user.userID, child: directory.rawValue)
  }
  private var title: LocalizedStringKey {
    switch selection {
    case .followers: "Followers"
    case .following: "Following"
    case .verified: "Verified followers"
    case .known: "Followers you know"
    }
  }
}
