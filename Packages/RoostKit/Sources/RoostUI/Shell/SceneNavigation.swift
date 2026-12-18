import Foundation
public import Observation
public import RoostDomain
public import RoostIdentity

@MainActor @Observable
public final class RouteStack {
  public var path: [AppRoute] = []
  public init() {}
}
/// A request for a tab's root page to scroll back to its top; each one has a new serial.
public struct ReadingTopRequest: Equatable, Sendable {
  public let tab: AppTab
  public let serial: UInt64
}
/// Owns per-scene tab selection, independent per-tab navigation stacks, configured bottom-bar
/// tabs (2...5 unique tabs, device-scoped) and whether the account drawer is open. Isolates
/// navigation stacks across account switches and routes links targeting hidden tabs onto the
/// active stack via `AppTab.fallbackRoute`. Every link or tab request closes the drawer first.
@MainActor @Observable
public final class SceneNavigation {
  public private(set) var account: AccountRef?
  public var selectedTab: AppTab = .home
  public private(set) var configuredTabs: [AppTab] = TabBarConfiguration.defaultTabs
  public private(set) var pendingLink: LinkResolution?
  public let home = RouteStack()
  public let search = RouteStack()
  public let notifications = RouteStack()
  public let bookmarks = RouteStack()
  private let extraStacks: [AppTab: RouteStack]
  /// The pinned list or community Home shows in place of the home timeline, by its entry ID;
  /// nil shows the home timeline in the account's chosen order.
  public private(set) var homePinned: String?
  /// The latest request for a root page to return to its top, from choosing its tab again.
  public private(set) var topRequest: ReadingTopRequest?
  private var pinned: Set<String> = []
  /// The account drawer over the tabs: opened from a tab root's account picture or its left
  /// edge, closed by any navigation the scene receives.
  public private(set) var drawerPresented = false
  public init() {
    extraStacks = [
      .messages: RouteStack(),
      .lists: RouteStack(),
      .communities: RouteStack(),
      .drafts: RouteStack(),
      .history: RouteStack(),
      .likes: RouteStack(),
    ]
  }

  /// Syncs the active bottom-bar tabs. Removing the currently selected tab moves selection to its
  /// nearest neighbor; the removed tab's path is cleared.
  public func syncConfiguredTabs(_ tabs: [AppTab]) {
    let resolved = tabs.isEmpty ? TabBarConfiguration.defaultTabs : tabs
    let previous = configuredTabs
    configuredTabs = resolved
    guard !resolved.contains(selectedTab) else { return }
    let oldTab = selectedTab
    let oldIndex = previous.firstIndex(of: oldTab) ?? 0
    stack(oldTab).path.removeAll()
    selectedTab = resolved[min(oldIndex, resolved.count - 1)]
  }

  /// Opens the account drawer over the shown tab.
  public func presentDrawer() {
    drawerPresented = true
  }

  public func dismissDrawer() {
    drawerPresented = false
  }

  /// Choosing the tab already shown goes back to its root page, or from there to the top.
  public func reselect(_ tab: AppTab) {
    drawerPresented = false
    guard configuredTabs.contains(tab) else {
      open(.tab(tab))
      return
    }
    guard tab == selectedTab else {
      selectedTab = tab
      return
    }
    if stack(tab).path.isEmpty {
      topRequest = ReadingTopRequest(tab: tab, serial: (topRequest?.serial ?? 0) + 1)
    } else {
      stack(tab).path.removeAll()
    }
  }

  /// Shows a pinned timeline on Home, or the home timeline again for nil. A timeline that is not
  /// pinned (any more) is not shown.
  public func showPinned(_ id: String?) {
    guard let id else {
      homePinned = nil
      return
    }
    if pinned.contains(id) { homePinned = id }
  }

  /// Follows the pinned timelines currently offered; when the one Home shows is unpinned
  /// elsewhere, Home returns to the home timeline.
  public func syncPinned(_ ids: [String]) {
    pinned = Set(ids)
    if let homePinned, !pinned.contains(homePinned) { self.homePinned = nil }
  }

  public func bind(_ account: AccountRef?) {
    guard self.account != account else { return }
    let initial = self.account == nil
    self.account = account
    drawerPresented = false
    for tab in AppTab.allCases { stack(tab).path.removeAll() }
    pinned = []
    homePinned = nil
    selectedTab = configuredTabs.contains(.home) ? .home : (configuredTabs.first ?? .home)
    if initial, account != nil, let pendingLink {
      self.pendingLink = nil
      open(pendingLink)
    } else {
      pendingLink = nil
    }
  }
  public func stack(_ tab: AppTab) -> RouteStack {
    switch tab {
    case .home: home
    case .search: search
    case .notifications: notifications
    case .bookmarks: bookmarks
    default: extraStacks[tab] ?? home
    }
  }
  /// A visible editor's confirmed post returns to its community in the current tab.
  /// A job belonging to an older account session cannot move the current reader.
  @discardableResult public func showPostedCommunity(_ id: String, owner: AccountRef) -> Bool {
    guard account == owner, !id.isEmpty, id.utf8.count <= 1024 else { return false }
    drawerPresented = false
    let current = stack(selectedTab)
    let route = AppRoute.community(id)
    if let index = current.path.lastIndex(of: route) {
      current.path = Array(current.path.prefix(through: index))
    } else {
      current.path.append(route)
    }
    return true
  }
  /// `inPlace` is for links tapped inside a page: a hashtag search opens over the current page,
  /// so Back returns to the post, instead of switching to the Search tab as a deep link does.
  public func open(_ resolution: LinkResolution, inPlace: Bool = false) {
    guard resolution != .unsupported else { return }
    if case .externalWeb = resolution { return }
    guard account != nil else {
      pendingLink = resolution
      return
    }
    drawerPresented = false
    switch resolution {
    case .tab(let tab):
      if configuredTabs.contains(tab) {
        selectedTab = tab
        stack(tab).path.removeAll()
      } else {
        if !configuredTabs.contains(selectedTab), let first = configuredTabs.first {
          selectedTab = first
        }
        let fallback = tab.fallbackRoute
        if stack(selectedTab).path.last != fallback {
          stack(selectedTab).path.append(fallback)
        }
      }
    case .route(let route):
      switch route {
      case .search where inPlace, .messages where inPlace, .conversation where inPlace:
        break
      case .search, .explore, .newsStory, .connectPeople:
        if configuredTabs.contains(.search) { selectedTab = .search }
      case .messages:
        if configuredTabs.contains(.messages) {
          selectedTab = .messages
          stack(.messages).path.removeAll()
          return
        }
      case .conversation:
        if configuredTabs.contains(.messages) { selectedTab = .messages }
      case .lists where !inPlace && configuredTabs.contains(.lists):
        selectedTab = .lists
        stack(.lists).path.removeAll()
        return
      case .communities where !inPlace && configuredTabs.contains(.communities):
        selectedTab = .communities
        stack(.communities).path.removeAll()
        return
      case .readingHistory where !inPlace && configuredTabs.contains(.history):
        selectedTab = .history
        stack(.history).path.removeAll()
        return
      case .likedPosts where !inPlace && configuredTabs.contains(.likes):
        selectedTab = .likes
        stack(.likes).path.removeAll()
        return
      case .drafts where !inPlace && configuredTabs.contains(.drafts):
        selectedTab = .drafts
        stack(.drafts).path.removeAll()
        return
      default:
        break
      }
      if !configuredTabs.contains(selectedTab), let first = configuredTabs.first {
        selectedTab = first
      }
      if stack(selectedTab).path.last != route { stack(selectedTab).path.append(route) }
    case .externalWeb, .unsupported: break
    }
  }
}

extension AppTab {
  /// Whether a tab's root page has New post in its bar. Every timeline root does (Home only
  /// while "Hide Home compose buttons" is off); Lists and Drafts have their own Create there,
  /// Search its filters, and Messages nothing.
  nonisolated static func showsComposeButton(_ tab: AppTab, hideHomeComposer: Bool) -> Bool {
    switch tab {
    case .home: !hideHomeComposer
    case .notifications, .bookmarks, .communities, .history, .likes: true
    case .search, .messages, .lists, .drafts: false
    }
  }

  /// Roots whose page puts tools of its own in the bar beside New post.
  nonisolated static func hasOwnBarTools(_ tab: AppTab) -> Bool {
    tab == .communities || tab == .history
  }
}
