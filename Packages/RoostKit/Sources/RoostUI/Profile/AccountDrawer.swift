#if canImport(UIKit)
  import RoostApplication
  import RoostDomain
  import RoostIdentity
  import RoostMedia
  import SwiftUI

  /// The account drawer a tab root's account picture opens: the account at the top with the
  /// counts its profile states, the other accounts and the account panel, then its profile and every
  /// place the bottom bar leaves out, then Settings and About. A drawer has no navigation stack
  /// of its own, so every row is a button: the shell closes the drawer and pushes the page on
  /// the current tab, and Drafts opens as a sheet.
  struct AccountDrawer: View {
    let account: AccountRef
    /// The account's profile as last saved or read; nil until one is known.
    let user: UserRowModel?
    /// The account picture the tab root's button already shows, drawn until the drawer's
    /// larger one has loaded, so the drawer never opens on a grey circle.
    var loadedPicture: CGImage? = nil
    /// The names saved at sign-in, shown until the profile is known.
    let registration: AccountRegistration?
    let reading: ReadingServices
    /// The places not in the bottom bar, in the order the drawer lists them.
    let entries: [AppTab]
    /// Shown on the Notifications row while there are unread notifications.
    var unreadNotifications = false
    /// Whether the drawer is open; opening it counts the drafts again.
    var presented = false
    let refresh: () async -> Void
    /// Closes the drawer and pushes the route on the current tab.
    let open: @MainActor (AppRoute) -> Void
    let openAccounts: () -> Void
    let openDrafts: () -> Void
    /// Counts the account's saved drafts and threads on this device; nil when they can't be read.
    var countDrafts: (() async -> Int?)? = nil
    /// Whether the drafts sheet is open; closing it counts the drafts again.
    var browsingDrafts = false
    /// The other signed-in accounts offered beside this one.
    var shortcuts: [DrawerAccountShortcut] = []
    /// Switches to a ready account or opens the account panel for one that is not.
    var choose: (DrawerAccountShortcut) -> Void = { _ in }
    /// Whether an account change may start now; none can while another is being saved.
    var switchingEnabled = true
    @State private var draftCount: Int?
    @State private var pictureLoaded = false
    /// The other accounts' profiles as saved on this device; nothing is read from X for them.
    @State private var profiles: [AccountID: UserRecord] = [:]
    @Environment(\.displayScale) private var scale
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric private var scaledAvatar: CGFloat = 56
    /// The picture grows with the text, but not past leaving the name room to read.
    private var avatarSize: CGFloat { min(scaledAvatar, 80) }
    private var ownProfile: AppRoute { .user(.id(UserIdentity(userID: account.id.userID))) }

    var body: some View {
      ScrollView {
        VStack(alignment: .leading, spacing: 0) {
          header
            .padding(.bottom, DrawerMetrics.headerBottom)
          primaryRow("Profile", systemImage: "person") { open(ownProfile) }
            .accessibilityIdentifier("me-profile")
          ForEach(entries, id: \.self) { entry($0) }
          Divider().padding(.vertical, ReadingStyle.rowTop)
          secondaryRow("Settings", systemImage: "gearshape") { open(.settings) }
            .accessibilityIdentifier("me-settings")
          secondaryRow("About Roost", systemImage: "info.circle") { open(.setting(.about)) }
            .accessibilityIdentifier("open-about")
        }
        .padding(.horizontal, ReadingStyle.pageInset)
        .padding(.vertical, ReadingStyle.rowTop)
        // The drawer stays built beside the tabs; the status bar scrolls the page's list.
        .leavesStatusBarTapToPage()
      }
      .refreshable { await refresh() }
      // The counts open their lists through the same route as the rows.
      .environment(\.openRoute, RouteOpener(open: open))
      .task(id: shortcuts.map(\.account.reference)) {
        var saved: [AccountID: UserRecord] = [:]
        for shortcut in shortcuts {
          if let profile = try? await reading.reader.cachedProfile(
            owner: shortcut.account.reference)
          {
            saved[shortcut.id] = profile
          }
        }
        guard !Task.isCancelled else { return }
        profiles = saved
      }
      .task(id: DraftCountKey(account: account, browsing: browsingDrafts, presented: presented)) {
        guard presented, !browsingDrafts, let countDrafts else { return }
        let count = await countDrafts()
        guard !Task.isCancelled else { return }
        draftCount = count
      }
    }

    // MARK: Header

    /// At accessibility sizes the account buttons go under the picture, where the name has
    /// the drawer's whole width.
    private var header: some View {
      VStack(alignment: .leading, spacing: ReadingStyle.columnSpacing) {
        let top =
          typeSize.isAccessibilitySize
          ? AnyLayout(VStackLayout(alignment: .leading, spacing: ReadingStyle.columnSpacing))
          : AnyLayout(HStackLayout(alignment: .top, spacing: ReadingStyle.columnSpacing))
        top {
          Button {
            open(ownProfile)
          } label: {
            avatar
          }
          .buttonStyle(.plain)
          .accessibilityLabel(Text("Profile"))
          .accessibilityIdentifier("drawer-avatar")
          if !typeSize.isAccessibilitySize { Spacer(minLength: ReadingStyle.columnSpacing) }
          accountButtons
        }
        VStack(alignment: .leading, spacing: ReadingStyle.lineGap) {
          Text(name).font(.title3.weight(.bold))
          if let username {
            Text("@\(username)").font(.subheadline).foregroundStyle(.secondary)
              .lineLimit(1).truncationMode(.middle)
          }
        }
        .accessibilityElement(children: .combine)
        if user?.posts != nil || user?.following != nil || user?.followers != nil {
          counts
        } else if user == nil {
          // The counts' line is kept until the profile is known, so they fade in where they
          // belong instead of pushing the rows down.
          CountRow { CountLink(value: 0, noun: Text("Following")) }.hidden()
            .accessibilityHidden(true)
        }
      }
      // A profile read for the first time fades its name and counts in.
      .animation(ReadingStyle.fade, value: user == nil)
    }

    /// Up to two other accounts, one tap from switching, then the account panel, where
    /// accounts are added, signed in again and removed.
    private var accountButtons: some View {
      HStack(spacing: ReadingStyle.inlineGap) {
        ForEach(shortcuts) { shortcut in
          shortcutButton(shortcut)
        }
        // "More" is the ellipsis everywhere; here in a circle as round as the pictures beside it.
        Button(action: openAccounts) {
          Image(systemName: "ellipsis").font(.body.weight(.semibold))
            .frame(width: ReadingStyle.smallAvatar, height: ReadingStyle.smallAvatar)
            .background(.fill.tertiary, in: Circle())
            .minimumTapTarget()
        }
        .buttonStyle(.plain).foregroundStyle(.primary)
        .accessibilityLabel(Text("Accounts"))
        .accessibilityIdentifier("manage-accounts")
      }
    }

    /// Another account's cached picture, or its first letter so two placeholders differ.
    private func shortcutButton(_ shortcut: DrawerAccountShortcut) -> some View {
      let profile = profiles[shortcut.id]
      let username = profile?.username ?? shortcut.account.registration.username
      let name = profile?.name ?? shortcut.account.registration.displayName
      let label = username.map { "@" + $0 } ?? name ?? String(localized: "Account")
      return Button {
        choose(shortcut)
      } label: {
        AccountPanelAvatar(
          owner: shortcut.account.reference, url: profile?.avatarURL, reading: reading,
          diameter: ReadingStyle.smallAvatar,
          initial: DrawerAccountShortcut.initial(username: username, name: name)
        )
        // An account that needs signing in again still opens (the panel says what to do), so
        // it is marked in its corner rather than dimmed, which would read as disabled.
        .overlay(alignment: .bottomTrailing) {
          if shortcut.action == .openPanel {
            Image(systemName: NoticeTone.unknown.symbol)
              .symbolRenderingMode(.palette)
              .foregroundStyle(.white, NoticeTone.unknown.color)
              .font(.caption)
              .padding(DrawerMetrics.badgeRing).background(.background, in: Circle())
              .offset(x: DrawerMetrics.badgeRing * 2, y: DrawerMetrics.badgeRing * 2)
          }
        }
        .minimumTapTarget()
      }
      .buttonStyle(.plain)
      .disabled(!switchingEnabled)
      .accessibilityLabel(Text("Switch to \(label)"))
      .accessibilityValue(
        shortcut.action == .openPanel ? Text("Needs attention") : Text(verbatim: "")
      )
      .accessibilityIdentifier("drawer-account-\(shortcut.id.userID)")
    }

    private var username: String? { user?.username ?? registration?.username }

    private var name: String {
      user?.name ?? registration?.displayName
        ?? String(localized: "Account")
    }

    @ViewBuilder private var avatar: some View {
      if let url = user?.avatar, let resource = try? ImageVariantResolver.resolve(url) {
        let standIn = pictureLoaded ? nil : loadedPicture
        ZStack {
          if let standIn {
            Image(decorative: standIn, scale: scale).resizable()
          }
          RemoteImage(
            request: ImageRequest(
              resource: resource, access: .account(account),
              environment: reading.network.environment,
              maximumDimension: max(1, Int(avatarSize * scale))), loader: reading.images,
            contentMode: .fill, avatarDiameter: avatarSize,
            onLoadedChange: { pictureLoaded = $0 }
          )
          .opacity(standIn == nil ? 1 : 0)
        }
        .frame(width: avatarSize, height: avatarSize).clipShape(Circle())
        .hairline(in: Circle())
      } else {
        Image(systemName: "person.crop.circle.fill").resizable().foregroundStyle(.secondary)
          .frame(width: avatarSize, height: avatarSize)
          .hairline(in: Circle())
      }
    }

    /// The profile header's counts, in its order and size; the posts count opens the profile,
    /// whose posts come first, as the other two open their lists.
    private var counts: some View {
      let me = UserIdentity(userID: account.id.userID)
      return CountRow {
        if let following = user?.following {
          CountLink(
            value: following, noun: Text("Following"), route: .userDirectory(me, .following),
            identifier: "profile-following")
        }
        if let followers = user?.followers {
          CountLink(
            value: followers, noun: CountLink.followers(followers),
            route: .userDirectory(me, .followers), identifier: "profile-followers")
        }
        if let posts = user?.posts {
          CountLink(
            value: posts, noun: CountLink.posts(posts), action: { open(ownProfile) },
            identifier: "me-posts-count")
        }
      }
      .accessibilityElement(children: .contain)
      .accessibilityIdentifier("me-counts")
    }

    // MARK: Rows

    /// One place the bottom bar leaves out, named as its tab.
    @ViewBuilder private func entry(_ tab: AppTab) -> some View {
      if tab == .drafts {
        primaryRow(
          verbatim: appTabTitleString(.drafts), systemImage: appTabSystemImage(.drafts),
          action: openDrafts
        ) {
          // How many are waiting, as Settings shows a value beside its row.
          // It fades in when first counted, then rolls as drafts come and go.
          ZStack {
            if let draftCount, draftCount > 0 {
              Text(draftCount, format: .number).monospacedDigit().foregroundStyle(.secondary)
                .rollingCount(draftCount)
                .accessibilityIdentifier("me-drafts-count")
            }
          }
          .animation(ReadingStyle.fade, value: (draftCount ?? 0) > 0)
        }
        .accessibilityIdentifier("me-drafts")
      } else {
        primaryRow(
          verbatim: appTabTitleString(tab), systemImage: appTabSystemImage(tab),
          action: { open(tab.fallbackRoute) }
        ) {
          ZStack {
            if tab == .notifications, unreadNotifications { UnreadDot() }
          }
          .animation(ReadingStyle.fade, value: unreadNotifications)
        }
        .accessibilityValue(
          tab == .notifications && unreadNotifications ? Text("New") : Text(verbatim: "")
        )
        .accessibilityIdentifier(Self.entryIdentifier(tab))
      }
    }

    static func entryIdentifier(_ tab: AppTab) -> String {
      switch tab {
      case .likes: "me-liked-posts"
      default: "me-" + tab.rawValue
      }
    }

    private func primaryRow(
      _ title: LocalizedStringKey, systemImage: String, action: @escaping () -> Void
    ) -> some View {
      row(Text(title), systemImage: systemImage, primary: true, action: action) { EmptyView() }
    }

    private func primaryRow<Trailing: View>(
      verbatim title: String, systemImage: String, action: @escaping () -> Void,
      @ViewBuilder trailing: () -> Trailing
    ) -> some View {
      row(Text(verbatim: title), systemImage: systemImage, primary: true, action: action) {
        trailing()
      }
    }

    private func secondaryRow(
      _ title: LocalizedStringKey, systemImage: String, action: @escaping () -> Void
    ) -> some View {
      row(Text(title), systemImage: systemImage, primary: false, action: action) { EmptyView() }
    }

    /// Main rows read large, as the places they open; Settings and About are smaller.
    private func row<Trailing: View>(
      _ title: Text, systemImage: String, primary: Bool, action: @escaping () -> Void,
      @ViewBuilder trailing: () -> Trailing
    ) -> some View {
      Button(action: action) {
        HStack(spacing: DrawerMetrics.iconSpacing) {
          Label {
            title.font(primary ? .title3.weight(.semibold) : .body)
              .multilineTextAlignment(.leading)
          } icon: {
            Image(systemName: systemImage)
          }
          .labelStyle(
            .iconColumn(
              spacing: DrawerMetrics.iconSpacing, iconFont: primary ? .title3 : .body,
              columnFont: .title3))
          Spacer(minLength: ReadingStyle.columnSpacing)
          trailing()
        }
        // Wrapped titles at large sizes keep a gap between rows.
        .padding(.vertical, ReadingStyle.inlineGap)
        .frame(
          maxWidth: .infinity,
          minHeight: primary ? DrawerMetrics.primaryRowHeight : ReadingStyle.minimumTap,
          alignment: .leading
        )
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain).foregroundStyle(.primary)
    }

    private struct DraftCountKey: Hashable {
      let account: AccountRef
      let browsing: Bool
      let presented: Bool
    }
  }

  /// The drawer's own sizes: its place rows read larger than Settings and About below them.
  private nonisolated enum DrawerMetrics {
    /// Between the symbol column, as wide as Communities' symbol, and the title.
    static let iconSpacing = ReadingStyle.cardInset
    static let primaryRowHeight: CGFloat = 52
    static let headerBottom: CGFloat = ReadingStyle.pageInset
    /// The ring of page colour around the corner mark on an account that needs attention.
    static let badgeRing: CGFloat = 1.5
  }

#endif
