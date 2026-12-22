public import Foundation
public import RoostIdentity
import RoostLinks
import RoostText

/// Every tab that can sit in Roost's bottom tab bar. The default bar keeps the four core tabs
/// (`Home`, `Search`, `Notifications`, `Bookmarks`); device display settings can add, remove and
/// reorder tabs within compact-bar bounds. The account, the places the bar leaves out and the
/// settings open from the account drawer instead.
public enum AppTab: String, Sendable, CaseIterable, Hashable, Codable {
  case home, search, notifications, bookmarks, messages, lists, communities, drafts, history, likes

  /// Route pushed on the current stack when a link or shortcut targets a tab removed from the bar.
  public var fallbackRoute: AppRoute {
    switch self {
    case .home: .homeTimeline
    case .search: .searchRoot
    case .notifications: .notifications
    case .bookmarks: .bookmarks
    case .messages: .messages
    case .lists: .lists
    case .communities: .communities
    case .drafts: .drafts
    case .history: .readingHistory
    case .likes: .likedPosts
    }
  }

  /// The places the account drawer lists, in this order, when they are not in the bottom bar.
  public static let meEntryOrder: [AppTab] = [
    .home, .search, .notifications, .bookmarks, .messages, .history, .likes, .lists, .communities,
    .drafts,
  ]

  /// The account drawer's entries: every place the bottom bar leaves out, so each one is
  /// reachable from the bar or from the drawer, never from both. Messages and Likes need the
  /// account to use them.
  public static func meEntries(
    excluding bar: [AppTab], canReadOwnLikes: Bool = true, canUseChat: Bool = true
  ) -> [AppTab] {
    let shown = Set(bar)
    return meEntryOrder.filter { tab in
      !shown.contains(tab)
        && (tab != .likes || canReadOwnLikes)
        && (tab != .messages || canUseChat)
    }
  }
}

/// Validated order and membership of Roost's bottom tab bar.
public struct TabBarConfiguration: Sendable, Hashable, Codable {
  public static let minimumCount = 2
  /// A compact tab bar shows five tabs before it folds the rest into More, and iOS 27 turns a
  /// search-role tab that lands in More into an empty item that crashes when tapped. The bar
  /// therefore never holds more tabs than fit; `searchRoleFits` guards the role all the same.
  public static let maximumCount = compactVisibleCount
  public static let compactVisibleCount = 5
  public static let defaultTabs: [AppTab] = [.home, .search, .notifications, .bookmarks]
  public static let defaultValue = TabBarConfiguration(unchecked: defaultTabs)

  public let tabs: [AppTab]

  private init(unchecked tabs: [AppTab]) {
    self.tabs = tabs
  }

  public init?(_ tabs: [AppTab]) {
    guard (Self.minimumCount...Self.maximumCount).contains(tabs.count) else { return nil }
    var seen: Set<AppTab> = []
    for tab in tabs where !seen.insert(tab).inserted { return nil }
    self.tabs = tabs
  }

  /// Reads a saved or imported bar: names this version does not know are left out and the
  /// rest keep their order, then the usual count and uniqueness rules apply. Writing the result
  /// back stores only the tabs it kept.
  public init?(storedValue: String) {
    self.init(
      storedValue.split(separator: ",", omittingEmptySubsequences: false)
        .compactMap { AppTab(rawValue: String($0)) })
  }

  public var storedValue: String {
    tabs.map(\.rawValue).joined(separator: ",")
  }

  public var canAddMore: Bool { tabs.count < Self.maximumCount }
  public var canRemove: Bool { tabs.count > Self.minimumCount }
  public var isDefault: Bool { displayOrder.tabs == Self.defaultValue.displayOrder.tabs }

  /// The tabs as the bar shows them: the system keeps the Search tab apart at the bar's end,
  /// wherever the saved order has it.
  public var displayOrder: Self {
    guard tabs.contains(.search) else { return self }
    return Self(unchecked: tabs.filter { $0 != .search } + [.search])
  }

  public func availableToAdd(canReadOwnLikes: Bool = true, canUseChat: Bool = true) -> [AppTab] {
    let current = Set(tabs)
    return AppTab.allCases.filter { tab in
      !current.contains(tab)
        && (tab != .likes || canReadOwnLikes)
        && (tab != .messages || canUseChat)
    }
  }

  public func normalizedConfiguration(
    canReadOwnLikes: Bool = true, canUseChat: Bool = true
  ) -> TabBarConfiguration {
    guard !canReadOwnLikes || !canUseChat else { return self }
    var visible = tabs.filter { tab in
      (tab != .likes || canReadOwnLikes) && (tab != .messages || canUseChat)
    }
    if visible.count < Self.minimumCount {
      for fallback in Self.defaultTabs where !visible.contains(fallback) {
        if (fallback != .likes || canReadOwnLikes) && (fallback != .messages || canUseChat) {
          visible.append(fallback)
          if visible.count == Self.minimumCount { break }
        }
      }
    }
    return TabBarConfiguration(visible) ?? Self.defaultValue
  }

  /// Whether the Search tab may take the system's search role in a bar of these tabs: only
  /// while none of them overflows into More.
  public static func searchRoleFits(_ tabs: [AppTab]) -> Bool {
    tabs.count <= compactVisibleCount
  }

  public func effectiveTabs(canReadOwnLikes: Bool = true, canUseChat: Bool = true) -> [AppTab] {
    normalizedConfiguration(canReadOwnLikes: canReadOwnLikes, canUseChat: canUseChat).tabs
  }

  public func adding(_ tab: AppTab) -> Self? {
    guard !tabs.contains(tab) else { return nil }
    return Self(tabs + [tab])
  }

  public func removing(_ tab: AppTab) -> Self? {
    guard tabs.contains(tab) else { return nil }
    return Self(tabs.filter { $0 != tab })
  }

  public func moving(fromOffsets source: IndexSet, toOffset destination: Int) -> Self? {
    guard !source.isEmpty, source.allSatisfy({ tabs.indices.contains($0) }) else { return nil }
    var next = tabs
    let moved = source.sorted().map { next[$0] }
    for index in source.sorted(by: >) {
      next.remove(at: index)
    }
    let removedBeforeDestination = source.filter { $0 < destination }.count
    let target = max(0, min(next.count, destination - removedBeforeDestination))
    next.insert(contentsOf: moved, at: target)
    return Self(next)
  }

  public func moving(_ tab: AppTab, by offset: Int) -> Self? {
    guard let index = tabs.firstIndex(of: tab) else { return nil }
    let target = index + offset
    guard tabs.indices.contains(target), target != index else { return nil }
    var next = tabs
    next.remove(at: index)
    next.insert(tab, at: target)
    return Self(next)
  }
}
public enum UserRoute: Sendable, Hashable, Codable {
  case id(UserIdentity)
  case username(String)
}
public enum ProfileSection: String, Sendable, Hashable, Codable, CaseIterable {
  case posts, replies, reposts, media, articles
  public var queryChild: String? { self == .posts ? nil : rawValue }
}
public enum ProfileTimelineSort: String, Sendable, Hashable, Codable, CaseIterable {
  case latest, popular
}
public enum UserDirectory: String, Sendable, Hashable, Codable, CaseIterable {
  case followers, following, verified, known
}
public enum PostInteractionDirectory: String, Sendable, Hashable, Codable {
  case quotes, reposts, likes
}
public enum RelationshipDirectory: String, Sendable, Hashable, Codable {
  case blocked, muted
}
/// Lists related to a user: the lists it is on, and the lists it made or follows.
public enum UserListDirectory: String, Sendable, Hashable, Codable {
  case memberships, combined
}
/// A settings page. Each one is a route pushed on the current tab, so choosing the tab again
/// returns from any of them to its root, and `roost://settings/<page>` opens one by its raw value.
public enum SettingsRoute: String, Sendable, Hashable, Codable, CaseIterable {
  /// Every way of hiding posts, accounts and notifications, gathered on one page.
  case filtering
  case localFilters = "local_filters"
  case hiddenTopics = "hidden_topics"
  case mutedWords = "muted_words"
  case notificationFilters = "notification_filters"
  case timelines
  case appearance
  case tabBar = "tab_bar"
  case postDisplay = "post_display"
  case postActions = "post_actions"
  case translation
  case playback, browsing, posting
  case storage
  /// Export, import and defaults for both the account's and this device's settings.
  case backup
  case diagnostics, about
}
public enum MediaRoute: Sendable, Hashable, Codable {
  case photo(Int)
  case video(Int)
}
public enum AppRoute: Sendable, Hashable, Codable {
  case post(PostIdentity, media: MediaRoute? = nil)
  case user(UserRoute)
  case userDirectory(UserIdentity, UserDirectory)
  case relationshipDirectory(RelationshipDirectory)
  case hiddenReplies(PostIdentity)
  case editHistory(PostIdentity)
  case postInteractions(PostIdentity, PostInteractionDirectory)
  case list(String)
  case listMembers(String)
  case listAddMembers(String)
  case listFollowers(String)
  /// Lists X suggests to the signed-in account.
  case listDiscovery
  case userLists(UserIdentity, UserListDirectory)
  /// The signed-in account's own list directory.
  case lists
  case readingHistory
  /// Only the signed-in account's private Likes timeline; no user identifier is accepted.
  case likedPosts
  /// The communities the signed-in account has joined.
  case communities
  case community(String)
  /// A community's members, with its moderators a tab away.
  case communityMembers(String)
  /// X's search within one community, optionally starting from a query.
  case communitySearch(String, query: String?)
  /// Communities X suggests to the signed-in account.
  case communityDiscovery
  case topic(String)
  /// One account-scoped custom timeline source created via interactive request sniffing.
  case customTimeline(UUID)
  case search(query: String, filter: String?)
  /// A post search limited to one account's posts, opened from its profile.
  case authorSearch(SearchAuthor)
  case explore, connectPeople
  case newsStory(String)
  /// The signed-in account's direct messages and XChat inbox.
  case messages
  /// One opaque direct-message or XChat conversation.
  case conversation(String)
  /// One opaque Audio Space for live listening or replay.
  case space(String)
  /// One opaque live or replay broadcast.
  case broadcast(String)
  case homeTimeline
  case searchRoot
  case notifications
  case bookmarks
  case drafts
  /// The settings overview the account drawer opens: content, app, and data and security.
  case settings
  case setting(SettingsRoute)

  /// A settings page where reading-stream write banners stay hidden.
  public var isSetting: Bool {
    switch self {
    case .setting, .settings: true
    default: false
    }
  }
}
public enum LinkResolution: Sendable, Equatable {
  case tab(AppTab)
  case route(AppRoute)
  case externalWeb(URL)
  case unsupported
}

/// Public web addresses for sharing. Each one resolves back to the same route.
public enum CanonicalLink {
  public static func user(_ username: String) -> URL? {
    LinkGrammar.canonicalWebURL(for: .username(username))
  }

  /// The post's address under its author's username, or under `i` when there is no username
  /// or it does not form an address that leads back to the post (too long, say). Nil only when
  /// the post identifier itself cannot.
  public static func post(_ id: PostIdentity, username: String?) -> URL? {
    LinkGrammar.canonicalPostURL(id: id.postID, username: username)
  }

  public static func space(_ id: String) -> URL? {
    LinkGrammar.canonicalWebURL(for: .space(id))
  }

  public static func broadcast(_ id: String) -> URL? {
    LinkGrammar.canonicalWebURL(for: .broadcast(id))
  }
}

/// Maps links targeting natively unavailable surfaces (such as live Chat or Audio Spaces when
/// disabled in the current build) to an equivalent web URL on X.
public enum UnavailableRouteFallback {
  public static func webURL(
    for resolution: LinkResolution,
    originalURL: URL,
    canUseChat: Bool,
    canListenSpaces: Bool
  ) -> URL? {
    let isHTTP = originalURL.scheme.map { ["http", "https"].contains($0.lowercased()) } ?? false
    switch resolution {
    case .route(.space(let id)) where !canListenSpaces:
      return isHTTP ? originalURL : LinkGrammar.canonicalWebURL(for: .space(id))
    case .route(.broadcast(let id)) where !canListenSpaces:
      return isHTTP ? originalURL : LinkGrammar.canonicalWebURL(for: .broadcast(id))
    case .route(.messages) where !canUseChat, .tab(.messages) where !canUseChat:
      return isHTTP ? originalURL : LinkGrammar.canonicalWebURL(for: .messages)
    case .route(.conversation(let id)) where !canUseChat:
      return isHTTP ? originalURL : LinkGrammar.canonicalWebURL(for: .conversation(id))
    default:
      return nil
    }
  }
}

/// Parses external and `roost://` deep links into semantic `LinkResolution` routes by delegating
/// URL grammar validation and parsing to `RoostLinks.LinkGrammar`.
public enum LinkResolver {
  public static func resolve(_ url: URL) -> LinkResolution {
    switch LinkGrammar.parse(url) {
    case .unsupported:
      return .unsupported
    case .externalWeb(let webURL):
      return .externalWeb(webURL)
    case .target(let target):
      return mapTarget(target)
    }
  }

  private static func mapTarget(_ target: LinkTarget) -> LinkResolution {
    switch target {
    case .home:
      return .tab(.home)
    case .notifications:
      return .tab(.notifications)
    case .bookmarks:
      return .tab(.bookmarks)
    case .settings(.none):
      return .route(.settings)
    case .settings(.some(let page)):
      guard let route = SettingsRoute(rawValue: page) else { return .unsupported }
      return .route(.setting(route))
    case .likes:
      return .route(.likedPosts)
    case .search(.none, _):
      return .tab(.search)
    case .search(.some(let query), let filter):
      return .route(.search(query: query, filter: filter))
    case .explore:
      return .route(.explore)
    case .connectPeople:
      return .route(.connectPeople)
    case .newsStory(let id):
      return .route(.newsStory(id))
    case .post(let id, let media):
      let mappedMedia: MediaRoute? =
        switch media {
        case .none: nil
        case .photo(let index): .photo(index)
        case .video(let index): .video(index)
        }
      return .route(.post(PostIdentity(postID: id), media: mappedMedia))
    case .userID(let id):
      return .route(.user(.id(UserIdentity(userID: id))))
    case .username(let name):
      return .route(.user(.username(name)))
    case .hashtag(let tag):
      return .route(.search(query: "#" + tag, filter: nil))
    case .cashtag(let tag):
      return .route(.search(query: "$" + tag, filter: nil))
    case .list(let id):
      return .route(.list(id))
    case .listMembers(let id):
      return .route(.listMembers(id))
    case .listFollowers(let id):
      return .route(.listFollowers(id))
    case .listDiscovery:
      return .route(.listDiscovery)
    case .communities:
      return .route(.communities)
    case .community(let id):
      return .route(.community(id))
    case .communityMembers(let id):
      return .route(.communityMembers(id))
    case .communitySearch(let id, let query):
      return .route(.communitySearch(id, query: query))
    case .communityDiscovery:
      return .route(.communityDiscovery)
    case .messages, .shareChat(.none):
      return .route(.messages)
    case .conversation(let id), .shareChat(.some(let id)):
      return .route(.conversation(id))
    case .space(let id):
      return .route(.space(id))
    case .broadcast(let id):
      return .route(.broadcast(id))
    case .shareCompose:
      return .route(.drafts)
    }
  }
}
