package import RoostDomain
import RoostIdentity
package import RoostMedia
import RoostPlatform
package import SwiftUI

#if canImport(UIKit)
  import UIKit
#endif

extension SavedImageQuality {
  package var mediaPreference: ImageQualityPreference {
    switch self {
    case .auto: .auto
    case .small: .explicit(.small)
    case .medium: .explicit(.medium)
    case .large: .explicit(.large)
    case .original: .explicit(.original)
    }
  }
}
extension SearchResultFilter {
  var queryFilter: String? {
    switch self {
    case .top: nil
    case .latest: "live"
    case .people: "user"
    case .photos: "image"
    case .videos: "video"
    case .lists: "list"
    }
  }
}
/// What the account chooses for itself: what it hides and how its timelines and search read.
/// Every settings row is a route, so the current tab's path holds the whole settings stack and
/// choosing the tab again returns to its root.
struct ContentPreferenceRows: View {
  var body: some View {
    SettingsLink("Filters and muting", systemImage: "line.3.horizontal.decrease", .filtering)
      .accessibilityIdentifier("open-filtering")
    SettingsLink("Timelines and search", systemImage: "list.bullet.rectangle", .timelines)
      .accessibilityIdentifier("open-account-preferences")
  }
}

/// The settings this device keeps for every account, in the order a post is seen and used.
struct AppSettingsRows: View {
  var body: some View {
    SettingsLink("Appearance", systemImage: "sun.max", .appearance)
      .accessibilityIdentifier("open-appearance-settings")
    SettingsLink("Post display", systemImage: "rectangle.and.text.magnifyingglass", .postDisplay)
      .accessibilityIdentifier("open-post-display-settings")
    SettingsLink("Translation", systemImage: "translate", .translation)
      .accessibilityIdentifier("open-translation-settings")
    SettingsLink("Playback and media", systemImage: "play.rectangle", .playback)
      .accessibilityIdentifier("open-playback-settings")
    SettingsLink("Browsing and navigation", systemImage: "safari", .browsing)
      .accessibilityIdentifier("open-browsing-settings")
    // Not the compose symbol: that one starts a new post everywhere else.
    SettingsLink("Posting and interactions", systemImage: "hand.tap", .posting)
      .accessibilityIdentifier("open-posting-settings")
  }
}

/// What keeps the app's data: the cache and the settings backups.
struct DataRows: View {
  var body: some View {
    SettingsLink("Storage", systemImage: "internaldrive", .storage)
      .accessibilityIdentifier("open-storage")
    SettingsLink("Backup and reset", systemImage: "archivebox", .backup)
      .accessibilityIdentifier("open-backup")
  }
}

/// About Roost, and the diagnostics this build keeps, where iOS settings end.
struct AboutRows: View {
  @Environment(\.readingDiagnostics.metricArchive) private var metricArchive
  var body: some View {
    SettingsLink("About Roost", systemImage: "info.circle", .about)
      .accessibilityIdentifier("settings-open-about")
    if metricArchive != nil {
      SettingsLink("Diagnostics", systemImage: "stethoscope", .diagnostics)
        .accessibilityIdentifier("settings-open-diagnostics")
    }
  }
}

/// A row of Settings that opens one of its pages: the page's symbol in the accent colour, in
/// hierarchical layers, before its title in the label colour. Pages below Settings list their
/// rows without symbols, as iOS Settings does.
private struct SettingsLink: View {
  let title: LocalizedStringKey
  let systemImage: String
  let route: SettingsRoute
  init(_ title: LocalizedStringKey, systemImage: String, _ route: SettingsRoute) {
    self.title = title
    self.systemImage = systemImage
    self.route = route
  }
  var body: some View {
    NavigationLink(value: AppRoute.setting(route)) {
      Label {
        Text(title).foregroundStyle(.primary)
      } icon: {
        Image(systemName: systemImage).symbolRenderingMode(.hierarchical).foregroundStyle(.tint)
      }
      .labelStyle(.iconColumn)
    }
  }
}

/// The page a settings route opens, for the account the scene shows. A page this account or
/// build cannot use, as a link may still name, says so instead.
struct SettingsPage: View {
  let route: SettingsRoute
  let owner: AccountRef
  let settings: SettingsServices
  let topics: SnoozeTopicsModel
  let searchHistory: SearchHistoryModel
  var canReadOwnLikes = true
  var canUseChat = true
  @Environment(\.readingDiagnostics.metricArchive) private var metricArchive
  var body: some View {
    let preferences = settings.preferences
    let x = settings.notificationFilters
    switch route {
    case .filtering: FilteringSettingsView(settings: settings, owner: owner)
    case .localFilters: FilterSettingsView(filters: settings.filters, owner: owner)
    case .hiddenTopics: SnoozeTopicsView(owner: owner, preferences: preferences, model: topics)
    case .mutedWords where x.keywords.available:
      MutedKeywordsView(model: x.keywords, owner: owner)
    case .notificationFilters where x.settings.available:
      NotificationFiltersView(model: x.settings, communities: x.communities, owner: owner)
    case .timelines:
      AccountPreferencesView(
        preferences: preferences, owner: owner, searchSafety: settings.searchSafety,
        history: searchHistory)
    case .appearance: AppearanceSettingsView(preferences: preferences)
    case .tabBar:
      TabBarSettingsView(
        preferences: preferences, canReadOwnLikes: canReadOwnLikes, canUseChat: canUseChat)
    case .postDisplay:
      PostDisplaySettingsView(preferences: preferences, translation: settings.translation)
    case .postActions: PostActionBarSettingsView(preferences: preferences)
    case .translation where settings.translation != nil:
      if let translation = settings.translation {
        TranslationSettingsView(preferences: preferences, translation: translation, owner: owner)
      }
    case .playback: PlaybackSettingsView(preferences: preferences)
    case .browsing: BrowsingSettingsView(preferences: preferences)
    case .posting: PostingSettingsView(preferences: preferences)
    case .storage: StorageSettingsView(storage: settings.storage)
    case .backup: PreferenceBackupView(preferences: preferences, owner: owner)
    case .diagnostics where metricArchive != nil:
      if let metricArchive { DiagnosticReportsView(archive: metricArchive) }
    case .about: AboutRoostView(preferences: preferences, updates: settings.updates)
    case .mutedWords, .notificationFilters, .diagnostics, .translation:
      PageState(
        failure: Text("Setting unavailable"), systemImage: "gearshape",
        description: Text("This account can’t use this setting in Roost.")
      )
      .accessibilityIdentifier("setting-unavailable")
    }
  }
}

/// Every way of hiding posts, accounts and notifications, grouped by where each is kept.
/// Hiding post types belongs to each timeline's own title menu; the page says where.
private struct FilteringSettingsView: View {
  let settings: SettingsServices
  let owner: AccountRef
  var body: some View {
    let x = settings.notificationFilters
    let sensitive = settings.sensitiveMedia
    ReadingForm {
      Section {
        NavigationLink(value: AppRoute.setting(.localFilters)) {
          LabeledContent("Local filters") {
            Text(verbatim: "\(settings.filters.local.count)")
          }
        }
        .accessibilityIdentifier("open-filters")
        NavigationLink("Hidden topics", value: AppRoute.setting(.hiddenTopics))
          .accessibilityIdentifier("account-hidden-topics")
        readingPreferenceToggle(key: .showSensitiveMedia, preferences: settings.preferences)
      } header: {
        Text("Only on this device")
      } footer: {
        SettingsFooterLines {
          Text(
            "To hide post types in one timeline, use “…” on Home or the page title elsewhere."
          )
          Text(
            "Sensitive photos and videos show without a cover unless X restricts them for this account. Turn this off to follow your setting on X."
          )
        }
      }
      DisclosureFilterSection(preferences: settings.preferences, owner: owner)
      PreferencesStatus(preferences: settings.preferences)
      Section {
        if x.keywords.available {
          NavigationLink("X muted words", value: AppRoute.setting(.mutedWords))
            .accessibilityIdentifier("open-x-muted-words")
        }
        NavigationLink("Muted accounts", value: AppRoute.relationshipDirectory(.muted))
          .accessibilityIdentifier("open-muted-accounts")
        NavigationLink("Blocked accounts", value: AppRoute.relationshipDirectory(.blocked))
          .accessibilityIdentifier("open-blocked-accounts")
        if sensitive.available { SensitiveMediaRows(model: sensitive) }
      } header: {
        Text("Saved on X")
      }
      // An unavailable write contract hides the remote preference entirely.
      if x.settings.available {
        Section("Notifications") {
          NavigationLink("Notification filters", value: AppRoute.setting(.notificationFilters))
            .accessibilityIdentifier("open-x-notification-filters")
        }
      }
    }
    .savingStatus(settings.preferences.saving)
    .accessibilityIdentifier("filtering-settings")
    .navigationTitle("Filters and muting")
    .task(id: owner) {
      guard sensitive.available, !Task.isCancelled else { return }
      await sensitive.loadIfNeeded()
    }
    .refreshable {
      if sensitive.available { await sensitive.load() }
    }
  }
}

/// How reading and saving the settings went, under the controls that change them. A save under
/// way shows as the page's subtitle (`savingStatus`), so changing a setting never adds a row.
struct PreferencesStatus: View {
  let preferences: PreferencesModel
  private var loading: Bool {
    preferences.deviceState == .loading || preferences.accountState == .loading
  }
  private var readFailed: Bool {
    preferences.deviceState == .failed || preferences.accountState == .failed
  }
  var body: some View {
    if loading || readFailed || !preferences.disabledKeys.isEmpty || preferences.writeFailed {
      Section {
        if loading { StatusRow(working: Text("Loading settings…")) }
        if readFailed {
          StatusRow(
            tone: .failure, Text("Saved settings could not be read. Your data has been kept."),
            retry: RetryAction {
              Task {
                await preferences.loadDevice()
                preferences.retryAccount()
              }
            })
        }
        if !preferences.disabledKeys.isEmpty {
          StatusRow(tone: .unknown, Text("Some saved settings require a newer version of Roost."))
        }
        if preferences.writeFailed {
          StatusRow(tone: .failure, Text("The setting could not be saved. Please try again."))
        }
      }
    }
  }
}

/// How the app looks: its theme, its accent and which tabs its bottom bar keeps. Themes and
/// accents are shown as what they look like and chosen with a tap; at accessibility sizes they
/// are the two menus they were, so no name is cut.
private struct AppearanceSettingsView: View {
  let preferences: PreferencesModel
  @Environment(\.dynamicTypeSize) private var dynamicType
  @Environment(\.verticalSizeClass) private var verticalSizeClass
  var body: some View {
    // On a landscape phone the sample would push the theme cards under the floating tab bar;
    // the page itself shows a chosen theme there.
    AppearanceSettingsForm(
      preferences: preferences, previewLast: verticalSizeClass == .compact
    ) {
      if dynamicType.isAccessibilitySize {
        Section {
          AppearanceMenus(preferences: preferences)
        }
      } else {
        Section {
          AppearanceThemeCards(preferences: preferences)
            .padding(.vertical, ReadingStyle.componentSpacing)
        } header: {
          Text(verbatim: preferenceTitle(.appearance))
        }
        Section {
          AppearanceAccentSwatches(preferences: preferences)
        } header: {
          HStack(alignment: .firstTextBaseline) {
            Text(verbatim: preferenceTitle(.accentColor))
            Spacer(minLength: ReadingStyle.groupGap)
            Text(verbatim: preferenceValue(.accentColor, preferences.accentColor.rawValue))
              .foregroundStyle(.secondary)
          }
        }
      }
      Section {
        NavigationLink(value: AppRoute.setting(.tabBar)) {
          LabeledContent("Bottom tab bar") {
            Text(verbatim: "\(preferences.tabBarConfiguration.tabs.count)")
          }
        }
        .accessibilityIdentifier("open-tab-bar-settings")
      }
      PreferencesStatus(preferences: preferences)
    }
    .navigationTitle("Appearance")
    .savingStatus(preferences.saving)
  }
}

/// The theme and accent as two value menus (colour rule 3), for accessibility sizes.
private struct AppearanceMenus: View {
  let preferences: PreferencesModel
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.displayScale) private var displayScale
  var body: some View {
    Picker(
      preferenceTitle(.appearance),
      selection: Binding(
        get: { preferences.appearance },
        set: { preferences.set(.appearance, value: $0.rawValue) })
    ) {
      ForEach(AppAppearance.allCases, id: \.self) { appearance in
        Text(preferenceValue(.appearance, appearance.rawValue)).tag(appearance)
      }
    }.disabled(!preferences.canWrite(.appearance)).accessibilityIdentifier("setting-appearance")
    Picker(
      preferenceTitle(.accentColor),
      selection: Binding(
        get: { preferences.accentColor },
        set: { preferences.set(.accentColor, value: $0.rawValue) })
    ) {
      ForEach(AccentChoice.allCases, id: \.self) { choice in
        Label {
          Text(preferenceValue(.accentColor, choice.rawValue))
        } icon: {
          accentSwatch(choice)
        }.tag(choice)
      }
    } currentValueLabel: {
      // The collapsed value sets its image flush against its text whatever the stack's
      // spacing, so the swatch carries the inline gap a symbol beside text has elsewhere.
      HStack(spacing: 0) {
        accentSwatch(preferences.accentColor, trailingGap: ReadingStyle.inlineGap)
        Text(preferenceValue(.accentColor, preferences.accentColor.rawValue))
      }
    }.disabled(!preferences.canWrite(.accentColor))
      .accessibilityIdentifier("setting-accentColor")
  }

  /// An accent's colour as a dot, drawn as an image so the menu keeps its colour.
  @ViewBuilder private func accentSwatch(_ choice: AccentChoice, trailingGap: CGFloat = 0)
    -> some View
  {
    #if canImport(UIKit)
      Image(
        uiImage: choice.swatchImage(
          colorScheme: colorScheme, displayScale: displayScale, trailingGap: trailingGap)
      )
      .renderingMode(.original)
    #else
      Image(systemName: "circle.fill").foregroundStyle(choice.color)
        .padding(.trailing, trailingGap)
    #endif
  }
}

struct TabBarSettingsView: View {
  let preferences: PreferencesModel
  let canReadOwnLikes: Bool
  let canUseChat: Bool

  private var configuration: TabBarConfiguration {
    preferences.tabBarConfiguration.normalizedConfiguration(
      canReadOwnLikes: canReadOwnLikes, canUseChat: canUseChat
    ).displayOrder
  }
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  private var writable: Bool { preferences.canWrite(.tabBarTabs) }
  /// A tab added, moved or removed (or the default tabs restored) moves between the groups
  /// and into its place, instead of appearing there.
  private func apply(_ next: TabBarConfiguration) {
    withAnimation(ReadingStyle.motion(reduced: reduceMotion)) {
      preferences.setTabBarConfiguration(next)
    }
  }
  private var available: [AppTab] {
    configuration.availableToAdd(canReadOwnLikes: canReadOwnLikes, canUseChat: canUseChat)
  }

  var body: some View {
    ReadingForm {
      Section {
        // Always in edit mode: drag handles to reorder and the system delete control, with
        // the same moves in each row's menu and as VoiceOver actions.
        ForEach(configuration.tabs.enumerated(), id: \.element) { index, tab in
          Label(appTabTitleString(tab), systemImage: appTabSystemImage(tab))
            .labelStyle(.iconColumn)
            .foregroundStyle(.primary)
            .readingContextMenu {
              if writable { tabActions(tab, index: index) }
            }
            .accessibilityActions {
              if writable { tabActions(tab, index: index) }
            }
            .deleteDisabled(!writable || !configuration.canRemove)
            .moveDisabled(!writable || tab == .search)
            .accessibilityIdentifier("tab-bar-active-" + tab.rawValue)
        }
        .onMove { source, destination in
          guard writable,
            let next = configuration.moving(fromOffsets: source, toOffset: destination)?
              .displayOrder
          else { return }
          // The dragged row is already where it was dropped.
          preferences.setTabBarConfiguration(next)
        }
        .onDelete { offsets in
          guard writable else { return }
          var next = configuration
          for tab in offsets.map({ configuration.tabs[$0] }) {
            guard let removed = next.removing(tab) else { return }
            next = removed
          }
          apply(next)
        }
      } header: {
        Text("Shown in tab bar")
      } footer: {
        Text(
          "Keep between 2 and 5 tabs in the bottom bar. Search always sits at its trailing end."
        )
      }

      Section {
        if available.isEmpty {
          InlineState(empty: Text("All available tabs are in the bottom bar."))
        } else {
          ForEach(available, id: \.self) { tab in
            Button {
              if let next = configuration.adding(tab) {
                apply(next)
              }
            } label: {
              // The insert control mirrors the system delete control on the rows above (same
              // size, white mark on its colour, same gap), so the tab symbols and titles of
              // both groups line up.
              HStack(spacing: ReadingStyle.groupGap) {
                RowEditMark(adding: true, enabled: writable && configuration.canAddMore)
                Label(appTabTitleString(tab), systemImage: appTabSystemImage(tab))
                  .labelStyle(.iconColumn)
                  .foregroundStyle(.primary)
                Spacer()
              }
              .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!writable || !configuration.canAddMore)
            .accessibilityIdentifier("tab-bar-add-" + tab.rawValue)
          }
        }
      } header: {
        Text("Available tabs")
      } footer: {
        if !configuration.canAddMore {
          Text("Remove a tab above to add another.")
        }
      }

      Section {
        Button("Reset to default tabs") {
          apply(.defaultValue)
        }
        .disabled(!writable || configuration.isDefault)
        .accessibilityIdentifier("tab-bar-reset")
      }

      PreferencesStatus(preferences: preferences)
    }
    .alwaysEditing(writable, rows: configuration.tabs)
    .accessibilityIdentifier("tab-bar-settings")
    .navigationTitle("Bottom tab bar")
    .savingStatus(preferences.saving)
  }

  @ViewBuilder private func tabActions(_ tab: AppTab, index: Int) -> some View {
    if tab != .search, index > 0 {
      Button("Move up", systemImage: "chevron.up") {
        if let next = configuration.moving(tab, by: -1) {
          apply(next)
        }
      }
      .accessibilityIdentifier("tab-bar-move-up-" + tab.rawValue)
    }
    if tab != .search, index < configuration.tabs.count(where: { $0 != .search }) - 1 {
      Button("Move down", systemImage: "chevron.down") {
        if let next = configuration.moving(tab, by: 1) {
          apply(next)
        }
      }
      .accessibilityIdentifier("tab-bar-move-down-" + tab.rawValue)
    }
    if configuration.canRemove {
      Button("Remove tab", systemImage: "minus.circle", role: .destructive) {
        if let next = configuration.removing(tab) {
          apply(next)
        }
      }
      .accessibilityIdentifier("tab-bar-remove-" + tab.rawValue)
    }
  }
}

private struct StorageSettingsView: View {
  let storage: CacheStorageModel
  @State private var confirmingClear = false
  /// How the reader's last clear went, while this page stays open: its sizes count down to
  /// what is left, and a success says so where a failure would. Sizes read again on a later
  /// visit just change.
  @State private var clearOutcome: Bool?
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  var body: some View {
    ReadingForm {
      Section {
        LabeledContent("Cached pages") {
          cacheSize(storage.usage?.pagesBytes)
        }
        .accessibilityIdentifier("storage-pages-usage")
        LabeledContent("Cached media") {
          cacheSize(storage.usage?.mediaBytes)
        }
        .accessibilityIdentifier("storage-media-usage")
        LabeledContent("Cached translations") {
          cacheSize(storage.usage?.translationsBytes)
        }
        .accessibilityIdentifier("storage-translations-usage")
        LabeledContent("Total") {
          cacheSize(storage.bytes)
        }
        .accessibilityIdentifier("storage-usage")
      } footer: {
        Text("Saved pages and media are also removed after 60 days, and media beyond 256 MB.")
      }
      .animation(
        clearOutcome != nil ? ReadingStyle.motion(reduced: reduceMotion) : nil,
        value: storage.usage
      )
      .animation(ReadingStyle.fade, value: storage.clearing)
      // The one destructive action, in a group of its own at the end.
      Section {
        // The size already shown names what goes; it is measured first only when unknown.
        Button("Clear cache", role: .destructive) {
          Task {
            if storage.usage == nil { await storage.refresh() }
            if !storage.clearing { confirmingClear = true }
          }
        }
        .disabled(storage.clearing || storage.measuring || storage.bytes == 0)
        .accessibilityIdentifier("clear-cache")
        .alert(
          "Clear cached pages and media?", isPresented: $confirmingClear
        ) {
          Button("Clear cache", role: .destructive) {
            Task {
              clearOutcome = nil
              await storage.clear()
              clearOutcome = !storage.failed
            }
          }
        } message: {
          Text(verbatim: clearMessage)
        }
        if storage.failed {
          StatusRow(tone: .failure, Text("Some cached content couldn't be removed. Try again."))
            .transition(.opacity)
        } else if clearOutcome == true {
          StatusRow(tone: .success, Text("Cache cleared"))
            .accessibilityIdentifier("storage-cleared")
            .transition(.opacity)
        }
      }
      .animation(ReadingStyle.fade, value: clearOutcome)
    }
    .navigationTitle("Storage")
    .task { await storage.refresh() }
    .onDisappear { clearOutcome = nil }
  }

  private var clearMessage: String {
    let consequence = String(
      localized:
        "Drafts, reading history, settings and accounts stay. Pages and images load again when you open them."
    )
    guard let bytes = storage.bytes else { return consequence }
    let size = Int64(bytes).formatted(.byteCount(style: .file))
    return String(localized: "Estimated space to free: \(size).") + "\n\n" + consequence
  }

  /// A size stays shown while it is cleared, dimmed, then counts down to what is left; a
  /// spinner stands in only for a size not known yet.
  @ViewBuilder private func cacheSize(_ bytes: Int?) -> some View {
    if let bytes, !storage.measuring {
      Text(Int64(bytes).formatted(.byteCount(style: .file)))
        .contentTransition(.numericText(value: Double(bytes)))
        .opacity(storage.clearing ? 0.4 : 1)
    } else if storage.measuring || storage.clearing {
      ProgressView()
    } else {
      Text("Unknown")
    }
  }
}

/// The account's timeline orders and Home choices, and its search choices: the default results
/// Roost keeps and the two search settings X keeps for the account.
private struct AccountPreferencesView: View {
  let preferences: PreferencesModel
  let owner: AccountRef
  let searchSafety: SearchSafetyModel
  let history: SearchHistoryModel
  var body: some View {
    ReadingForm {
      Section {
        Picker(
          preferenceTitle(.homeSort),
          selection: Binding(
            get: { preferences.homeSort(for: owner) },
            set: { preferences.set(.homeSort, value: $0.rawValue, owner: owner) })
        ) {
          if !preferences.hidesForYou(for: owner) {
            Text(preferenceValue(.homeSort, HomeTimelineSort.ranked.rawValue)).tag(
              HomeTimelineSort.ranked)
          }
          Text(preferenceValue(.homeSort, HomeTimelineSort.latest.rawValue)).tag(
            HomeTimelineSort.latest)
        }.disabled(!preferences.canWrite(.homeSort, owner: owner)).accessibilityIdentifier(
          "setting-home-sort")
        Picker(
          preferenceTitle(.followingOrder),
          selection: Binding(
            get: { preferences.followingOrder(for: owner) },
            set: { preferences.set(.followingOrder, value: $0.rawValue, owner: owner) })
        ) {
          Text(preferenceValue(.followingOrder, FollowingTimelineOrder.latest.rawValue)).tag(
            FollowingTimelineOrder.latest)
          Text(preferenceValue(.followingOrder, FollowingTimelineOrder.popular.rawValue)).tag(
            FollowingTimelineOrder.popular)
        }.disabled(!preferences.canWrite(.followingOrder, owner: owner)).accessibilityIdentifier(
          "setting-following-order")
        Picker(
          preferenceTitle(.replySort),
          selection: Binding(
            get: { preferences.replySort(for: owner) },
            set: { preferences.set(.replySort, value: $0.rawValue, owner: owner) })
        ) {
          Text(preferenceValue(.replySort, ReplySort.relevance.rawValue)).tag(ReplySort.relevance)
          Text(preferenceValue(.replySort, ReplySort.recent.rawValue)).tag(ReplySort.recent)
          Text(preferenceValue(.replySort, ReplySort.likes.rawValue)).tag(ReplySort.likes)
        }.disabled(!preferences.canWrite(.replySort, owner: owner)).accessibilityIdentifier(
          "setting-replySort")
        Picker(
          preferenceTitle(.communitySort),
          selection: Binding(
            get: { preferences.communitySort(for: owner) },
            set: { preferences.set(.communitySort, value: $0.rawValue, owner: owner) })
        ) {
          Text(preferenceValue(.communitySort, CommunityTimelineSort.latest.rawValue)).tag(
            CommunityTimelineSort.latest)
          Text(preferenceValue(.communitySort, CommunityTimelineSort.top.rawValue)).tag(
            CommunityTimelineSort.top)
        }.disabled(!preferences.canWrite(.communitySort, owner: owner))
      } header: {
        Text("Timelines")
      } footer: {
        Text(
          "Popular shows posts from accounts you follow in the order X ranks them. A refresh returns to the top."
        )
      }
      Section {
        readingPreferenceToggle(key: .hideForYou, preferences: preferences, owner: owner)
        readingPreferenceToggle(
          key: .hideRecommendedFollows, preferences: preferences,
          owner: owner)
        readingPreferenceToggle(
          key: .deduplicateHome, preferences: preferences,
          owner: owner)
      } header: {
        Text("Home")
      } footer: {
        Text(
          "Subscription and upgrade promotions stay hidden. Duplicate filtering keeps the first appearance and preserves conversations."
        )
      }
      Section {
        Picker(
          preferenceTitle(.searchFilter),
          selection: Binding(
            get: { preferences.searchFilter(for: owner) },
            set: { preferences.set(.searchFilter, value: $0.rawValue, owner: owner) })
        ) {
          Text(preferenceValue(.searchFilter, SearchResultFilter.top.rawValue)).tag(
            SearchResultFilter.top)
          Text(preferenceValue(.searchFilter, SearchResultFilter.latest.rawValue)).tag(
            SearchResultFilter.latest)
          Text(preferenceValue(.searchFilter, SearchResultFilter.people.rawValue)).tag(
            SearchResultFilter.people)
          Text(preferenceValue(.searchFilter, SearchResultFilter.photos.rawValue)).tag(
            SearchResultFilter.photos)
          Text(preferenceValue(.searchFilter, SearchResultFilter.videos.rawValue)).tag(
            SearchResultFilter.videos)
          Text("Lists").tag(SearchResultFilter.lists)
        }.disabled(!preferences.canWrite(.searchFilter, owner: owner)).accessibilityIdentifier(
          "setting-search-filter")
        if searchSafety.available { SearchSafetyRows(model: searchSafety) }
      } header: {
        Text("Search")
      } footer: {
        if searchSafety.available {
          Text("These two switches are saved to your X account.")
        }
      }
      SearchHistorySettingsSection(preferences: preferences, owner: owner, history: history)
      PreferencesStatus(preferences: preferences)
    }
    .navigationTitle("Timelines and search")
    .savingStatus(preferences.saving)
    .task(id: owner) {
      guard searchSafety.available, !Task.isCancelled else { return }
      await searchSafety.loadIfNeeded()
    }
    .refreshable {
      if searchSafety.available { await searchSafety.load() }
    }
  }
}
