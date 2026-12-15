import CoreGraphics
import Foundation
import RoostDomain
import RoostIdentity

/// Which timeline Home shows: the home timeline in one of its orders, or a pinned one.
nonisolated enum HomeFeed: Hashable, Sendable {
  case home(HomeTimelineSort)
  case pinned(String)

  /// Deterministic ordering key so `ForEach` in a `ZStack` never reorders retained views when
  /// least-recently-used recency changes.
  var stableOrderKey: String {
    switch self {
    case .home(.ranked): "0:ranked"
    case .home(.latest): "1:latest"
    case .pinned(let id): "2:\(id)"
    }
  }
}

/// Account-scoped identity for a retained Home segment page so switching accounts never reuses
/// a prior account's view state, controller, or reading position.
nonisolated struct HomeSegmentInstanceID: Hashable, Sendable {
  let account: AccountRef
  let feed: HomeFeed
}

/// Pure UIKit-free bounded LRU retention and anchor-bookkeeping policy for Home's segment pages.
///
/// Default limit is 4 (matching `CommunitiesPage`), keeping both built-in Home feeds (`For You`
/// and `Following`) plus the two most recently visited pinned timelines warm for zero-frame
/// switching while bounding concurrent `TimelinePageModel` / `UICollectionView` memory.
nonisolated struct HomeSegmentRetentionPolicy: Equatable, Sendable {
  static let defaultLimit = 4

  struct SynchronizationResult: Equatable, Sendable {
    let accountChanged: Bool
    let evicted: [HomeFeed]
  }

  let limit: Int
  private(set) var activeAccount: AccountRef?
  private(set) var retained: RetainedPages<HomeFeed>
  private(set) var savedAnchors: [HomeFeed: ViewportAnchor] = [:]

  init(limit: Int = Self.defaultLimit) {
    self.limit = max(1, limit)
    self.retained = RetainedPages(limit: self.limit)
  }

  var retainedOrder: [HomeFeed] { retained.order }

  static func isValid(_ feed: HomeFeed, availablePinIDs: Set<String>, hidesForYou: Bool) -> Bool {
    switch feed {
    case .home(.ranked): !hidesForYou
    case .home(.latest): true
    case .pinned(let id): availablePinIDs.contains(id)
    }
  }

  mutating func recordAnchor(_ anchor: ViewportAnchor?, for feed: HomeFeed, account: AccountRef) {
    guard activeAccount == account else { return }
    if let anchor {
      savedAnchors[feed] = anchor
    } else {
      savedAnchors.removeValue(forKey: feed)
    }
  }

  func savedAnchor(for feed: HomeFeed, account: AccountRef) -> ViewportAnchor? {
    guard activeAccount == account else { return nil }
    return savedAnchors[feed]
  }

  @discardableResult
  mutating func synchronize(
    account: AccountRef,
    selected: HomeFeed?,
    availablePinIDs: Set<String>,
    hidesForYou: Bool
  ) -> SynchronizationResult {
    var accountChanged = false
    if activeAccount != account {
      activeAccount = account
      retained.removeAll()
      savedAnchors.removeAll()
      accountChanged = true
    }

    let pruned = retained.removeAll { feed in
      !Self.isValid(feed, availablePinIDs: availablePinIDs, hidesForYou: hidesForYou)
    }
    for feed in pruned {
      savedAnchors.removeValue(forKey: feed)
    }

    var evicted = pruned
    if let selected,
      Self.isValid(selected, availablePinIDs: availablePinIDs, hidesForYou: hidesForYou)
    {
      evicted.append(contentsOf: retained.visit(selected))
    }

    return SynchronizationResult(accountChanged: accountChanged, evicted: evicted)
  }

  /// Stable-ordered segment instances to mount for `account` right now, safe to read during
  /// SwiftUI body evaluation even before `.onChange` synchronizes an account or selection switch.
  func stableOrderedInstances(
    for account: AccountRef,
    including selected: HomeFeed?,
    availablePinIDs: Set<String>,
    hidesForYou: Bool
  ) -> [HomeSegmentInstanceID] {
    var feeds: [HomeFeed] =
      activeAccount == account
      ? retained.order.filter {
        Self.isValid($0, availablePinIDs: availablePinIDs, hidesForYou: hidesForYou)
      }
      : []
    if let selected,
      Self.isValid(selected, availablePinIDs: availablePinIDs, hidesForYou: hidesForYou),
      !feeds.contains(selected)
    {
      if feeds.count >= limit {
        feeds.removeFirst(feeds.count - limit + 1)
      }
      feeds.append(selected)
    }
    return
      feeds
      .sorted { $0.stableOrderKey < $1.stableOrderKey }
      .map { HomeSegmentInstanceID(account: account, feed: $0) }
  }
}

/// Pure query resolution for any Home segment (active or retained in background).
nonisolated struct HomeSegmentQueryResolution: Equatable, Sendable {
  let query: QueryIdentity?
  let usesTopicFallback: Bool

  static func resolve(
    feed: HomeFeed,
    account: AccountRef,
    pinned: [PinnedTimelineItem],
    preferencesReady: Bool,
    communitySort: CommunityTimelineSort,
    homeQuery: (HomeTimelineSort) -> QueryIdentity?,
    homeFallbackQuery: (HomeTimelineSort) -> QueryIdentity?
  ) -> Self {
    switch feed {
    case .home(let sort):
      if let query = homeQuery(sort) {
        return Self(query: query, usesTopicFallback: false)
      }
      if let fallback = homeFallbackQuery(sort) {
        return Self(query: fallback, usesTopicFallback: true)
      }
      return Self(query: nil, usesTopicFallback: false)

    case .pinned(let id):
      guard let item = pinned.first(where: { $0.id == id }) else {
        return Self(query: nil, usesTopicFallback: false)
      }
      switch item.route {
      case .list(let listID):
        return Self(
          query: QueryIdentity(
            account: account.id, timeline: .list, owner: listID, sort: "latest"),
          usesTopicFallback: false)
      case .community(let communityID):
        guard preferencesReady else { return Self(query: nil, usesTopicFallback: false) }
        return Self(
          query: QueryIdentity(
            account: account.id, timeline: .community, owner: communityID,
            sort: communitySort.rawValue),
          usesTopicFallback: false)
      case .topic(let topicID):
        return Self(
          query: QueryIdentity(account: account.id, timeline: .topic, owner: topicID),
          usesTopicFallback: false)
      case .customTimeline(let customID):
        return Self(
          query: QueryIdentity(
            account: account.id, timeline: .custom, owner: customID.uuidString),
          usesTopicFallback: false)
      default:
        return Self(query: nil, usesTopicFallback: false)
      }
    }
  }
}

/// Pure UIKit-free translation from tab reselection inputs to a one-shot controller command.
nonisolated enum HomeReselectionCommand: Equatable, Sendable {
  case none
  case scrollToTop(animated: Bool, clearNewPosts: Bool, refreshLatest: Bool)
  case restoreAnchor(ViewportAnchor)

  static func resolve(
    state: inout HomeReselectionState,
    mode: HomeReselection,
    isHomeRoot: Bool,
    atTop: Bool,
    animating: Bool,
    anchor: ViewportAnchor?,
    reduceMotion: Bool
  ) -> Self {
    guard isHomeRoot else {
      return .scrollToTop(animated: !reduceMotion, clearNewPosts: false, refreshLatest: false)
    }
    switch state.select(mode: mode, atTop: atTop, animating: animating, anchor: anchor) {
    case .none:
      return .none
    case .top(let refresh):
      return .scrollToTop(
        animated: !reduceMotion, clearNewPosts: true, refreshLatest: refresh)
    case .restore(let saved):
      return .restoreAnchor(saved)
    }
  }
}

/// Pure inset and top-threshold calculations shared between Home's strip container and the
/// collection controller.
nonisolated enum HomeScrollControllerMetrics {
  static func isAtTop(contentOffsetY: CGFloat, adjustedTopInset: CGFloat) -> Bool {
    guard contentOffsetY.isFinite, adjustedTopInset.isFinite else { return true }
    return (contentOffsetY + adjustedTopInset) <= 2.0
  }

  static func sanitizedInsetHeight(_ height: CGFloat) -> CGFloat {
    guard height.isFinite, height > 0.5 else { return 0 }
    return height
  }

  static func combinedTopAdditionalInset(
    extraTop: CGFloat, statusBars: CGFloat, typeControls: CGFloat
  ) -> CGFloat {
    sanitizedInsetHeight(extraTop) + sanitizedInsetHeight(statusBars)
      + sanitizedInsetHeight(typeControls)
  }
}
