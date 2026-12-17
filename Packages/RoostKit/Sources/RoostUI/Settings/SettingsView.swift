package import RoostDomain
import RoostIdentity
package import RoostMedia
import RoostPlatform
package import SwiftUI

#if canImport(UIKit)
  import UIKit
#endif

/// Timelines and posts sit on the chosen page color; forms and lists keep their own.
struct ReadingPageBackground: ViewModifier {
  @Environment(\.readingDisplay.pageBackground) private var background
  func body(content: Content) -> some View {
    #if os(iOS)
      // Keep one structural view identity across appearance switches so tabs and pushed pages
      // are not torn down when toggling between custom backgrounds (.dim/.paper) and system ones.
      content.containerBackground(for: .navigation) {
        if let background { background }
      }
    #else
      content
    #endif
  }
}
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
extension AppAppearance {
  package var colorScheme: ColorScheme? {
    switch self {
    case .system: nil
    case .light, .paper: .light
    case .dark, .dim: .dark
    }
  }
  /// The page behind timelines and posts; nil keeps the system background.
  package var pageBackground: Color? {
    switch self {
    case .system, .light, .dark: nil
    // A soft dark page, lighter than black so cards and separators keep two layers.
    case .dim: Color(red: 0.086, green: 0.098, blue: 0.122)
    // The post image's paper tone; primary text on it stays well above 4.5:1.
    case .paper: Color(red: 0.980, green: 0.965, blue: 0.933)
    }
  }
}
extension AccentChoice {
  package var color: Color {
    switch self {
    case .system: .accentColor
    case .indigo: .indigo
    case .teal: .teal
    case .green: .green
    case .orange: .orange
    case .pink: .pink
    }
  }

  #if canImport(UIKit)
    var swatchUIColor: UIColor {
      switch self {
      case .system: UIColor(named: "AccentColor") ?? .systemBlue
      case .indigo: .systemIndigo
      case .teal: .systemTeal
      case .green: .systemGreen
      case .orange: .systemOrange
      case .pink: .systemPink
      }
    }

    /// Pre-rendered original-mode circle so UIKit's `UIMenu` preserves each swatch's color
    /// instead of tinting a template SF Symbol with the active accent color.
    func swatchImage(colorScheme: ColorScheme, displayScale: CGFloat) -> UIImage {
      let traits = UITraitCollection { mutableTraits in
        mutableTraits.userInterfaceStyle = colorScheme == .dark ? .dark : .light
        mutableTraits.displayScale = max(displayScale, 1)
      }
      let fill = swatchUIColor.resolvedColor(with: traits)
      let format = UIGraphicsImageRendererFormat(for: traits)
      format.opaque = false
      let size = CGSize(width: 16, height: 16)
      let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
        fill.setFill()
        context.cgContext.fillEllipse(in: CGRect(origin: .zero, size: size))
      }
      return image.withRenderingMode(.alwaysOriginal)
    }
  #endif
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
    NavigationLink(value: AppRoute.setting(.filtering)) {
      Label("Filters and muting", systemImage: "line.3.horizontal.decrease.circle")
        .foregroundStyle(.primary)
    }
    .accessibilityIdentifier("open-filtering")
    NavigationLink(value: AppRoute.setting(.timelines)) {
      Label("Timelines and search", systemImage: "list.bullet.rectangle").foregroundStyle(.primary)
    }
    .accessibilityIdentifier("open-account-preferences")
  }
}

/// The settings this device keeps for every account, in the order a post is seen and used.
struct AppSettingsRows: View {
  var body: some View {
    NavigationLink(value: AppRoute.setting(.appearance)) {
      Label("Appearance", systemImage: "sun.max").foregroundStyle(.primary)
    }
    .accessibilityIdentifier("open-appearance-settings")
    NavigationLink(value: AppRoute.setting(.postDisplay)) {
      Label("Post display", systemImage: "rectangle.and.text.magnifyingglass").foregroundStyle(
        .primary)
    }.accessibilityIdentifier("open-post-display-settings")
    NavigationLink(value: AppRoute.setting(.translation)) {
      Label("Translation", systemImage: "translate").foregroundStyle(.primary)
    }.accessibilityIdentifier("open-translation-settings")
    NavigationLink(value: AppRoute.setting(.playback)) {
      Label("Playback and media", systemImage: "play.rectangle").foregroundStyle(.primary)
    }.accessibilityIdentifier("open-playback-settings")
    NavigationLink(value: AppRoute.setting(.browsing)) {
      Label("Browsing and navigation", systemImage: "safari").foregroundStyle(.primary)
    }.accessibilityIdentifier("open-browsing-settings")
    NavigationLink(value: AppRoute.setting(.posting)) {
      Label("Posting and interactions", systemImage: "square.and.pencil").foregroundStyle(.primary)
    }.accessibilityIdentifier("open-posting-settings")
  }
}

/// What keeps the app's data: the cache and the settings backups.
struct DataRows: View {
  var body: some View {
    NavigationLink(value: AppRoute.setting(.storage)) {
      Label("Storage", systemImage: "internaldrive").foregroundStyle(.primary)
    }
    .accessibilityIdentifier("open-storage")
    NavigationLink(value: AppRoute.setting(.backup)) {
      Label("Backup and reset", systemImage: "clock.arrow.circlepath")
        .foregroundStyle(.primary)
    }
    .accessibilityIdentifier("open-backup")
  }
}

/// The page a settings route opens, for the account the scene shows. A page this account or
/// build cannot use, as a link may still name, says so instead.
struct SettingsPage: View {
  let route: SettingsRoute
  let owner: AccountRef
  let settings: SettingsServices
  let topics: SnoozeTopicsModel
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
        preferences: preferences, owner: owner, searchSafety: settings.searchSafety)
    case .appearance: AppearanceSettingsView(preferences: preferences)
    case .tabBar:
      TabBarSettingsView(
        preferences: preferences, canReadOwnLikes: canReadOwnLikes, canUseChat: canUseChat)
    case .postDisplay:
      PostDisplaySettingsView(preferences: preferences, translation: settings.translation)
    case .postActions: PostActionBarSettingsView(preferences: preferences)
    case .translation where settings.translation != nil:
      if let translation = settings.translation {
        TranslationSettingsView(preferences: preferences, translation: translation)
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
      ContentUnavailableView {
        Label("Setting unavailable", systemImage: "gearshape")
      } description: {
        Text("This account can’t use this setting in Roost.")
      }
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
    Form {
      Section {
        NavigationLink(value: AppRoute.setting(.localFilters)) {
          LabeledContent("Local filters") {
            Text(verbatim: "\(settings.filters.local.count)")
          }
        }
        .accessibilityIdentifier("open-filters")
        NavigationLink("Hidden topics", value: AppRoute.setting(.hiddenTopics))
          .accessibilityIdentifier("account-hidden-topics")
      } header: {
        Text("Only on this device")
      } footer: {
        Text("To hide reposts, replies or quotes in one timeline, tap its title.")
      }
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

/// How the app looks: its theme, its accent and which tabs its bottom bar keeps.
private struct AppearanceSettingsView: View {
  let preferences: PreferencesModel
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.displayScale) private var displayScale
  var body: some View {
    AppearanceSettingsForm(preferences: preferences) {
      Section {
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
              #if canImport(UIKit)
                Image(
                  uiImage: choice.swatchImage(
                    colorScheme: colorScheme, displayScale: displayScale)
                )
                .renderingMode(.original)
              #else
                Image(systemName: "circle.fill").foregroundStyle(choice.color)
              #endif
            }.tag(choice)
          }
        }.disabled(!preferences.canWrite(.accentColor))
          .accessibilityIdentifier("setting-accentColor")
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

struct TabBarSettingsView: View {
  let preferences: PreferencesModel
  let canReadOwnLikes: Bool
  let canUseChat: Bool

  private var configuration: TabBarConfiguration {
    preferences.tabBarConfiguration.normalizedConfiguration(
      canReadOwnLikes: canReadOwnLikes, canUseChat: canUseChat)
  }
  private var writable: Bool { preferences.canWrite(.tabBarTabs) }
  private var available: [AppTab] {
    configuration.availableToAdd(canReadOwnLikes: canReadOwnLikes, canUseChat: canUseChat)
  }

  var body: some View {
    Form {
      Section {
        // Always in edit mode: drag handles to reorder and the system delete control, with
        // the same moves in each row's menu and as VoiceOver actions.
        ForEach(configuration.tabs.enumerated(), id: \.element) { index, tab in
          Label(appTabTitleString(tab), systemImage: appTabSystemImage(tab))
            .foregroundStyle(.primary)
            .contextMenu {
              if writable { tabActions(tab, index: index) }
            }
            .accessibilityActions {
              if writable { tabActions(tab, index: index) }
            }
            .deleteDisabled(!writable || !configuration.canRemove)
            .moveDisabled(!writable)
            .accessibilityIdentifier("tab-bar-active-" + tab.rawValue)
        }
        .onMove { source, destination in
          guard writable,
            let next = configuration.moving(fromOffsets: source, toOffset: destination)
          else { return }
          preferences.setTabBarConfiguration(next)
        }
        .onDelete { offsets in
          guard writable else { return }
          var next = configuration
          for tab in offsets.map({ configuration.tabs[$0] }) {
            guard let removed = next.removing(tab) else { return }
            next = removed
          }
          preferences.setTabBarConfiguration(next)
        }
      } header: {
        Text("Shown in tab bar")
      } footer: {
        Text(
          "Keep between 2 and 5 tabs in the bottom bar."
        )
      }

      Section {
        if available.isEmpty {
          Text("All available tabs are in the bottom bar.").foregroundStyle(.secondary)
        } else {
          ForEach(available, id: \.self) { tab in
            Button {
              if let next = configuration.adding(tab) {
                preferences.setTabBarConfiguration(next)
              }
            } label: {
              HStack(spacing: 12) {
                Image(systemName: "plus.circle.fill")
                  .foregroundStyle(writable && configuration.canAddMore ? .green : .secondary)
                Label(appTabTitleString(tab), systemImage: appTabSystemImage(tab))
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
          preferences.setTabBarConfiguration(.defaultValue)
        }
        .disabled(!writable || configuration.isDefault)
        .accessibilityIdentifier("tab-bar-reset")
      }

      PreferencesStatus(preferences: preferences)
    }
    .alwaysEditing(writable, refreshTrigger: Set(configuration.tabs))
    .accessibilityIdentifier("tab-bar-settings")
    .navigationTitle("Bottom tab bar")
    .savingStatus(preferences.saving)
  }

  @ViewBuilder private func tabActions(_ tab: AppTab, index: Int) -> some View {
    if index > 0 {
      Button("Move up", systemImage: "chevron.up") {
        if let next = configuration.moving(tab, by: -1) {
          preferences.setTabBarConfiguration(next)
        }
      }
      .accessibilityIdentifier("tab-bar-move-up-" + tab.rawValue)
    }
    if index < configuration.tabs.count - 1 {
      Button("Move down", systemImage: "chevron.down") {
        if let next = configuration.moving(tab, by: 1) {
          preferences.setTabBarConfiguration(next)
        }
      }
      .accessibilityIdentifier("tab-bar-move-down-" + tab.rawValue)
    }
    if configuration.canRemove {
      Button("Remove tab", systemImage: "minus.circle", role: .destructive) {
        if let next = configuration.removing(tab) {
          preferences.setTabBarConfiguration(next)
        }
      }
      .accessibilityIdentifier("tab-bar-remove-" + tab.rawValue)
    }
  }
}

private struct StorageSettingsView: View {
  let storage: CacheStorageModel
  @State private var confirmingClear = false
  var body: some View {
    Form {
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
          Button("Clear cache", role: .destructive) { Task { await storage.clear() } }
        } message: {
          Text(verbatim: clearMessage)
        }
        if storage.failed {
          StatusRow(tone: .failure, Text("Some cached content couldn't be removed. Try again."))
        }
      } footer: {
        Text("Saved pages and media are also removed after 60 days, and media beyond 256 MB.")
      }
    }
    .navigationTitle("Storage")
    .task { await storage.refresh() }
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

  @ViewBuilder private func cacheSize(_ bytes: Int?) -> some View {
    if storage.measuring || storage.clearing {
      ProgressView()
    } else if let bytes {
      Text(Int64(bytes).formatted(.byteCount(style: .file)))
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
  var body: some View {
    Form {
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
