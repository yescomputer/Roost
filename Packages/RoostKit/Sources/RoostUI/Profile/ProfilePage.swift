import RoostDomain
import RoostIdentity
import SwiftUI

/// Each visited section owns a page, query, cursor, offline copy and reading position.
struct ProfilePage: View {
  let account: AccountRef
  let user: UserRoute
  let reading: ReadingServices
  @Environment(\.dynamicTypeSize) private var dynamicType
  @Environment(\.timelinePageVisible) private var active
  @State private var selection = ProfileSection.posts
  @State private var postSort = ProfileTimelineSort.latest
  @State private var mediaGrid = true
  @State private var visited: Set<ProfileSection> = [.posts]
  @State private var keyboardSelection = ReadingKeyboardSelection()
  @State private var postsModel = TimelinePageModel()
  var body: some View {
    VStack(spacing: 0) {
      ZStack {
        ForEach(Array(visited).sorted { $0.rawValue < $1.rawValue }, id: \.self) { feed in
          sectionPage(feed)
            .ownsNavigationChrome(false)
            .environment(\.timelinePageVisible, active && selection == feed)
            .opacity(selection == feed ? 1 : 0)
            .allowsHitTesting(selection == feed)
            .accessibilityHidden(selection != feed)
        }
      }
    }
    .stackedTimelineNavigation(query: query(selection), account: account)
    .environment(\.readingKeyboardSelection, keyboardSelection)
    .onChange(of: selection, initial: true) {
      visited.insert(selection)
      keyboardSelection.select(query(selection), owner: account)
    }
    .onChange(of: account) {
      postSort = .latest
      keyboardSelection.select(query(selection), owner: account)
    }
    .onChange(of: user) {
      postSort = .latest
      keyboardSelection.select(query(selection), owner: account)
    }
  }

  private struct ControlsToken: Hashable {
    let feed: ProfileSection
    let selection: ProfileSection
    let postSort: ProfileTimelineSort
    let mediaGrid: Bool
    let isAccessibilitySize: Bool
    let canReadReposts: Bool
    let canReadArticles: Bool
  }

  private struct BorrowedHeaderToken: Hashable {
    let account: AccountRef
    let user: UserRoute
  }

  private func sectionPage(_ feed: ProfileSection) -> TimelinePageView {
    let base = TimelinePageView(
      query: query(feed), account: account, reader: reading.reader,
      images: reading.images, environment: reading.network.environment, seen: reading.seen,
      model: feed == .posts ? postsModel : nil
    )
    .sectionControls(
      id: ControlsToken(
        feed: feed, selection: selection, postSort: postSort, mediaGrid: mediaGrid,
        isAccessibilitySize: dynamicType.isAccessibilitySize,
        canReadReposts: reading.availability.canReadProfileReposts,
        canReadArticles: reading.availability.canReadProfileArticles)
    ) {
      controls(for: feed)
    }
    .profileMediaGrid(feed == .media && mediaGrid && !dynamicType.isAccessibilitySize)
    .profilePostSort(feed == .posts ? postSort : .latest)

    guard feed != .posts else { return base }
    return
      base
      .ownerHeader(id: BorrowedHeaderToken(account: account, user: user)) {
        ProfileBorrowedHeader(
          postsModel: postsModel, user: user, reading: reading, account: account)
      }
      .fallbackEntityTitle(from: postsModel)
  }

  /// The sections, then what orders or lays out the shown one at the row's trailing end, so the
  /// list starts right under them. The trailing slot keeps one width in every section, so the
  /// segments do not move when the section changes. Accessibility sizes stack the two.
  @ViewBuilder private func controls(for feed: ProfileSection) -> some View {
    if dynamicType.isAccessibilitySize {
      VStack(alignment: .leading, spacing: 8) {
        picker.categoryPickerStyle().accessibilityIdentifier("profile-sections")
        if feed == .posts { sortMenu }
      }
    } else {
      HStack(alignment: .center, spacing: 12) {
        picker.categoryPickerStyle().accessibilityIdentifier("profile-sections")
        ZStack(alignment: .trailing) {
          sortMenu.opacity(feed == .posts ? 1 : 0).allowsHitTesting(feed == .posts)
            .accessibilityHidden(feed != .posts)
          if feed == .media { mediaLayoutToggle }
        }
      }
    }
  }

  /// An order, not a second set of sections: a compact menu that shows its current value,
  /// drawn like Explore's segment menu. The value is what a tap changes, so it takes the
  /// accent; a secondary style inside a menu label is a faded tint that reads as disabled.
  private var sortMenu: some View {
    Menu {
      Picker("Sort posts", selection: $postSort) {
        Text("Latest").tag(ProfileTimelineSort.latest)
        Text("Popular").tag(ProfileTimelineSort.popular)
      }
    } label: {
      MenuValueLabel { Text(postSort == .latest ? "Latest" : "Popular") }.font(.subheadline)
    }
    .fixedSize()
    .accessibilityLabel(Text("Sort posts"))
    .accessibilityValue(Text(postSort == .latest ? "Latest" : "Popular"))
    .accessibilityIdentifier("profile-post-sort")
  }

  private var mediaLayoutToggle: some View {
    Button {
      mediaGrid.toggle()
    } label: {
      Label(
        mediaGrid ? "Show posts" : "Media grid",
        systemImage: mediaGrid ? "list.bullet" : "square.grid.3x3"
      )
      .labelStyle(.iconOnly)
      .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
    }.accessibilityIdentifier("profile-media-layout")
  }

  private var picker: some View {
    Picker("Profile section", selection: $selection) {
      Text("Posts").tag(ProfileSection.posts)
      Text("Replies").tag(ProfileSection.replies)
      if reading.availability.canReadProfileReposts {
        Text("Reposts").tag(ProfileSection.reposts)
      }
      Text("Media").tag(ProfileSection.media)
      if reading.availability.canReadProfileArticles {
        Text("Articles").tag(ProfileSection.articles)
      }
    }
  }

  private func query(_ section: ProfileSection) -> QueryIdentity {
    let name: TimelineKind
    let owner: String
    switch user {
    case .id(let id): (name, owner) = (.user, id.userID)
    case .username(let username): (name, owner) = (.userName, username)
    }
    return QueryIdentity(
      account: account.id, timeline: name, owner: owner, child: section.queryChild,
      // The catalog's photos key reads UserMedia, which also returns videos and GIFs.
      filter: section == .media ? "photos" : "")
  }
}

/// The header the Posts page read. Other sections show it until their own page reads one, so
/// switching to a section that has not loaded keeps the header and the controls in place. Only
/// this view follows the Posts rows; the profile page and its sections do not re-run with them.
private struct ProfileBorrowedHeader: View {
  let postsModel: TimelinePageModel
  let user: UserRoute
  let reading: ReadingServices
  let account: AccountRef

  var body: some View {
    if let header {
      ProfileHeaderView(
        user: header, images: reading.images, environment: reading.network.environment,
        owner: account)
    }
  }

  private var header: UserRowModel? {
    postsModel.rows.lazy.flatMap(\.children).compactMap { child -> UserRowModel? in
      guard case .user(let value) = child.content else { return nil }
      switch user {
      case .id(let id): return value.id.userID == id.userID ? value : nil
      case .username(let name):
        return value.username?.lowercased() == name.lowercased() ? value : nil
      }
    }.first
  }
}
