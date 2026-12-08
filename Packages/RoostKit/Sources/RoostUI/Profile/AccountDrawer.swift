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
    /// The names saved at sign-in, shown until the profile is known.
    let registration: AccountRegistration?
    let reading: ReadingServices
    /// The places not in the bottom bar, in the order the drawer lists them.
    let entries: [AppTab]
    /// Shown on the Notifications row while there are unread notifications.
    var notificationBadge: Text? = nil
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
            .padding(.bottom, 20)
          primaryRow("Profile", systemImage: "person") { open(ownProfile) }
            .accessibilityIdentifier("me-profile")
          ForEach(entries, id: \.self) { entry($0) }
          Divider().padding(.vertical, 12)
          secondaryRow("Settings", systemImage: "gearshape") { open(.settings) }
            .accessibilityIdentifier("me-settings")
          secondaryRow("About Roost", systemImage: "info.circle") { open(.setting(.about)) }
            .accessibilityIdentifier("open-about")
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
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
      VStack(alignment: .leading, spacing: 10) {
        let top =
          typeSize.isAccessibilitySize
          ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
          : AnyLayout(HStackLayout(alignment: .top, spacing: 8))
        top {
          Button {
            open(ownProfile)
          } label: {
            avatar
          }
          .buttonStyle(.plain)
          .accessibilityLabel(Text("Profile"))
          .accessibilityIdentifier("drawer-avatar")
          if !typeSize.isAccessibilitySize { Spacer(minLength: 8) }
          accountButtons
        }
        VStack(alignment: .leading, spacing: 2) {
          Text(name).font(.title3.weight(.bold))
          if let username {
            Text("@\(username)").font(.callout).foregroundStyle(.secondary)
              .lineLimit(1).truncationMode(.middle)
          }
        }
        .accessibilityElement(children: .combine)
        if user?.posts != nil || user?.following != nil || user?.followers != nil {
          counts
        }
      }
    }

    /// Up to two other accounts, one tap from switching, then the account panel, where
    /// accounts are added, signed in again and removed.
    private var accountButtons: some View {
      HStack(spacing: 4) {
        ForEach(shortcuts) { shortcut in
          shortcutButton(shortcut)
        }
        Button(action: openAccounts) {
          Image(systemName: "ellipsis.circle").font(.title2)
            .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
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
          diameter: 34,
          initial: DrawerAccountShortcut.initial(username: username, name: name)
        )
        .opacity(shortcut.action == .switchAccount ? 1 : 0.5)
        .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .disabled(!switchingEnabled)
      .accessibilityLabel(Text("Switch to \(label)"))
      .accessibilityIdentifier("drawer-account-\(shortcut.id.userID)")
    }

    private var username: String? { user?.username ?? registration?.username }

    private var name: String {
      user?.name ?? registration?.displayName
        ?? String(localized: "Account")
    }

    @ViewBuilder private var avatar: some View {
      if let url = user?.avatar, let resource = try? ImageVariantResolver.resolve(url) {
        RemoteImage(
          request: ImageRequest(
            resource: resource, access: .account(account),
            environment: reading.network.environment,
            maximumDimension: max(1, Int(avatarSize * scale))), loader: reading.images,
          contentMode: .fill, avatarDiameter: avatarSize
        )
      } else {
        Image(systemName: "person.crop.circle.fill").resizable().foregroundStyle(.secondary)
          .frame(width: avatarSize, height: avatarSize)
      }
    }

    /// Side by side; one under another at accessibility sizes, where three would not fit.
    private var counts: some View {
      let layout =
        typeSize.isAccessibilitySize
        ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
        : AnyLayout(HStackLayout(spacing: 0))
      return layout {
        // The posts count opens the profile, whose posts come first, as the other two
        // counts open their lists.
        if let posts = user?.posts {
          Button {
            open(ownProfile)
          } label: {
            ProfileCount(value: posts, label: ProfileCount.postsLabel(posts))
          }
          .buttonStyle(.plain).foregroundStyle(.primary)
          .accessibilityIdentifier("me-posts-count")
        }
        if let following = user?.following {
          RelationshipCount(
            value: following, user: UserIdentity(userID: account.id.userID),
            directory: .following)
        }
        if let followers = user?.followers {
          RelationshipCount(
            value: followers, user: UserIdentity(userID: account.id.userID),
            directory: .followers)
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
          if let draftCount, draftCount > 0 {
            Text(draftCount, format: .number).monospacedDigit().foregroundStyle(.secondary)
              .accessibilityIdentifier("me-drafts-count")
          }
        }
        .accessibilityIdentifier("me-drafts")
      } else {
        primaryRow(
          verbatim: appTabTitleString(tab), systemImage: appTabSystemImage(tab),
          action: { open(tab.fallbackRoute) }
        ) {
          if tab == .notifications, let notificationBadge {
            notificationBadge.font(.caption.weight(.semibold)).foregroundStyle(.white)
              .padding(.horizontal, 8).padding(.vertical, 2)
              .background(.red, in: Capsule())
          }
        }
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
        HStack(spacing: primary ? 18 : 14) {
          Label {
            title.font(primary ? .title3.weight(.semibold) : .body)
              .multilineTextAlignment(.leading)
          } icon: {
            Image(systemName: systemImage).font(primary ? .title3 : .body)
          }
          .labelStyle(DrawerRowLabelStyle(spacing: primary ? 18 : 14))
          Spacer(minLength: 8)
          trailing()
        }
        // Wrapped titles at large sizes keep a gap between rows.
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, minHeight: primary ? 52 : 44, alignment: .leading)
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

  /// Icons in one column, so the titles line up whatever each symbol's width.
  private struct DrawerRowLabelStyle: LabelStyle {
    let spacing: CGFloat
    @ScaledMetric private var iconWidth: CGFloat = 28
    func makeBody(configuration: Configuration) -> some View {
      HStack(spacing: spacing) {
        configuration.icon.frame(width: iconWidth)
        configuration.title
      }
    }
  }
#endif
