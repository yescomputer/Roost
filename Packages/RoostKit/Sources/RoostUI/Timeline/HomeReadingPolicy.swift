import Foundation
import Observation
public import RoostDomain
import RoostIdentity
import SwiftUI

public nonisolated struct ReadingProjectionOptions: Sendable, Equatable {
  public var hideRecommendedFollows: Bool
  public var deduplicate: Bool
  public var hiddenPostTypes: Set<TimelinePostType>
  public init(
    hideRecommendedFollows: Bool = true, deduplicate: Bool = false,
    hiddenPostTypes: Set<TimelinePostType> = []
  ) {
    self.hideRecommendedFollows = hideRecommendedFollows
    self.deduplicate = deduplicate
    self.hiddenPostTypes = hiddenPostTypes
  }
}
nonisolated struct ReadingProjection {
  let rows: [TimelineEntryRow]
  let aliases: [String: String]
  init(_ input: [TimelineEntryRow], options: ReadingProjectionOptions) {
    var rows: [TimelineEntryRow] = []
    var aliases: [String: String] = [:]
    var representatives: [PostIdentity: String] = [:]
    for original in input {
      guard let row = Self.filter(original, hidden: options.hiddenPostTypes) else { continue }
      if options.hideRecommendedFollows, row.purpose == .followRecommendation { continue }
      // Conversation modules preserve their surrounding posts and navigation. A quote's own
      // identity is distinct from the post it quotes. Only ordinary single-post appearances merge.
      if options.deduplicate, !row.preservesContext, row.children.count == 1,
        case .post(let post) = row.children[0].content, post.available, let id = post.id
      {
        if let representative = representatives[id] {
          aliases[row.id.entryID] = representative
          continue
        }
        representatives[id] = row.id.entryID
      }
      rows.append(row)
    }
    self.rows = rows
    self.aliases = aliases
  }
  private static func filter(_ row: TimelineEntryRow, hidden: Set<TimelinePostType>)
    -> TimelineEntryRow?
  {
    guard !hidden.isEmpty else { return row }
    let children = row.children.filter { child in
      guard case .post(let post) = child.content, post.available else { return true }
      if hidden.contains(.reposts), post.isRepost { return false }
      if hidden.contains(.replies), post.replyTo != nil || post.replyAuthor != nil { return false }
      if hidden.contains(.quotes), post.quote != nil { return false }
      if hidden.contains(.media), !post.readingMedia.isEmpty { return false }
      return true
    }
    guard !children.isEmpty else { return nil }
    guard children.count != row.children.count else { return row }
    let ids = Set(children.map(\.id))
    var pendingGap = false
    var gaps: Set<String> = []
    for child in row.children {
      if row.windowGaps.contains(child.id) { pendingGap = true }
      if pendingGap, ids.contains(child.id) {
        gaps.insert(child.id)
        pendingGap = false
      }
    }
    return TimelineEntryRow(
      id: row.id, pinned: row.pinned, children: children,
      occurrences: row.occurrences.filter { ids.contains($0.childID ?? row.id.entryID) },
      unread: row.unread, purpose: row.purpose, preservesContext: row.preservesContext,
      windowGaps: gaps, notificationSources: row.notificationSources)
  }
}
nonisolated struct HomeReselectionState {
  enum Action: Equatable {
    case none
    case top(refresh: Bool)
    case restore(ViewportAnchor)
  }
  private(set) var returnAnchor: ViewportAnchor?
  mutating func reset() { returnAnchor = nil }
  mutating func select(mode: HomeReselection, atTop: Bool, animating: Bool, anchor: ViewportAnchor?)
    -> Action
  {
    guard !animating else { return .none }
    switch mode {
    case .topThenRefresh: return .top(refresh: atTop)
    case .topAndRefresh: return .top(refresh: true)
    case .topThenReturn:
      if atTop, let saved = returnAnchor {
        returnAnchor = nil
        return .restore(saved)
      }
      guard !atTop else { return .none }
      returnAnchor = anchor
      return .top(refresh: false)
    }
  }
}
/// The stored homeChrome key also controls other post feeds. Detail and directory pages
/// retain their navigation controls, and a short feed must not hide bars while bouncing.
nonisolated struct ReadingChromeState: Equatable, Sendable {
  static func supports(_ query: QueryIdentity) -> Bool {
    switch query.timeline {
    case .home, .bookmarks, .notifications, .list, .community, .topic, .custom, .likes,
      .user, .userName, .userPosts:
      true
    // People and list results are directories, which keep their bars.
    case .search: !["user", "list"].contains(query.child ?? "")
    default: false
    }
  }
  private(set) var hidden = false
  private var lastOffset: Double?
  private var distance: Double = 0
  private var skipsLayoutChange = false
  /// Where the bars last changed. While they resize, the scroll view can report this offset
  /// again between moving samples; returning to it is not a reverse gesture.
  private var toggleOffset: Double?
  private var coastDirection: Double = 0
  mutating func reset() { self = Self() }
  mutating func scrollPhaseChanged(coasting: Bool, velocity: Double? = nil) {
    if !coasting {
      coastDirection = 0
      skipsLayoutChange = false
      toggleOffset = nil
    } else if let velocity, velocity.isFinite, velocity != 0 {
      coastDirection = velocity > 0 ? 1 : -1
    }
  }
  mutating func observe(
    offset: Double, userScrolling: Bool, mode: HomeChrome, enabled: Bool,
    scrollableDistance: Double, layoutChanged: Bool = false, coasting: Bool = false
  ) {
    guard enabled, mode != .never, scrollableDistance > 64, offset.isFinite, offset > 2 else {
      reset()
      lastOffset = offset
      return
    }
    // Elastic travel outside the content is not a new reading direction. Bar animations can
    // deliver several inset changes, so ignore every changed layout, not just the next sample.
    let offset = min(offset, scrollableDistance)
    if layoutChanged {
      lastOffset = offset
      distance = 0
      skipsLayoutChange = false
      return
    }
    guard userScrolling else {
      lastOffset = offset
      distance = 0
      skipsLayoutChange = false
      return
    }
    if skipsLayoutChange || toggleOffset.map({ abs($0 - offset) < 0.5 }) == true {
      skipsLayoutChange = false
      lastOffset = offset
      return
    }
    // Lazy rows can revise the estimated bottom while a flick is still decelerating.
    // Compare both samples inside the current range so a shrinking bottom is not a reversal.
    let delta = offset - min(lastOffset ?? offset, scrollableDistance)
    lastOffset = offset
    if delta == 0 { return }
    if coasting {
      if coastDirection == 0 { coastDirection = delta > 0 ? 1 : -1 }
      // Elastic settling and lazy height corrections can reverse the offset during the
      // same flick. Only a new user gesture can reverse its reading direction.
      guard delta * coastDirection > 0 else { return }
    } else {
      coastDirection = 0
    }
    if (delta > 0) != (distance > 0) { distance = 0 }
    distance += delta
    if (!hidden && distance >= 64) || (hidden && distance <= -24) {
      hidden.toggle()
      distance = 0
      skipsLayoutChange = true
      toggleOffset = offset
    }
  }
}

/// Scroll-driven chrome, pinning, and entity-title state owned per page.
/// Kept off `TimelinePageView`'s `@State` so toggling these flags updates only the leaf
/// modifiers and overlays that render them instead of re-evaluating the entire timeline body.
@MainActor @Observable final class TimelineScrollSurfaceState {
  var chromeHidden = false
  var sectionControlsPinned = false
  var sectionControlsHeight: CGFloat = 0
  var headerScrolledOut = false
}

struct ReadingChromeVisibility: ViewModifier {
  let page: UUID
  let owner: AccountRef
  let surface: TimelineScrollSurfaceState
  let supportsChrome: Bool
  let hidesTabs: Bool
  let active: Bool
  @Environment(\.readingServices.readingChromeCoordinator) private var coordinator
  @Environment(\.readingKeyboardTab) private var tab
  @Environment(\.readingKeyboardDepth) private var depth
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  private var request: ReadingChromeRequest {
    ReadingChromeRequest(
      page: page, owner: owner, tab: tab, depth: depth,
      hidden: supportsChrome && surface.chromeHidden && active && !reduceMotion,
      hidesTabs: hidesTabs, active: active)
  }
  func body(content: Content) -> some View {
    content
      .onChange(of: request, initial: true) { old, new in
        // The bars slide with the reading direction instead of jumping.
        if old.hidden != new.hidden, !reduceMotion {
          withAnimation(.easeInOut(duration: 0.25)) { coordinator?.update(new, replacing: old) }
        } else {
          coordinator?.update(new, replacing: old)
        }
      }
      .onChange(of: coordinator?.owner) { coordinator?.update(request) }
      .onDisappear { coordinator?.retire(page: page, owner: owner) }
  }
}

nonisolated struct ReadingChromeRequest: Equatable {
  let page: UUID
  let owner: AccountRef
  let tab: AppTab?
  let depth: Int
  let hidden: Bool
  let hidesTabs: Bool
  let active: Bool
}

/// Each navigation container owns its bars. Hidden root pages and retained profile
/// sections report their own state without overriding the current destination.
/// Per-(tab, depth) slots isolate observation so hiding bars on one tab never invalidates
/// sibling tabs or unrelated stack depths.
@MainActor @Observable final class ReadingChromeCoordinator {
  private struct SlotKey: Hashable {
    let tab: AppTab
    let depth: Int
  }
  @MainActor @Observable final class Slot {
    var hidden = false
    var hidesTabs = false
  }
  let owner: AccountRef
  @ObservationIgnored private var requests: [UUID: ReadingChromeRequest] = [:]
  @ObservationIgnored private var slots: [SlotKey: Slot] = [:]
  init(owner: AccountRef) { self.owner = owner }
  func update(_ request: ReadingChromeRequest) {
    guard request.owner == owner else { return }
    let previous = requests[request.page]
    let next: ReadingChromeRequest? =
      (request.active && request.hidden && request.tab != nil) ? request : nil
    guard previous != next else { return }
    if let next {
      requests[request.page] = next
    } else {
      requests.removeValue(forKey: request.page)
    }
    refreshSlot(for: previous)
    refreshSlot(for: next)
  }
  /// A page that switches its query gets a new identity. Its old request goes with it, or a
  /// hide made before the switch would keep the bars away with nothing left to undo it.
  func update(_ request: ReadingChromeRequest, replacing old: ReadingChromeRequest) {
    if old.page != request.page { retire(page: old.page, owner: old.owner) }
    update(request)
  }
  func retire(page: UUID, owner: AccountRef) {
    guard owner == self.owner, let removed = requests.removeValue(forKey: page) else { return }
    refreshSlot(for: removed)
  }
  func hides(owner: AccountRef, tab: AppTab, depth: Int, tabs: Bool = false) -> Bool {
    guard owner == self.owner else { return false }
    let target = slot(for: SlotKey(tab: tab, depth: depth))
    return tabs ? target.hidesTabs : target.hidden
  }
  private func slot(for key: SlotKey) -> Slot {
    if let existing = slots[key] { return existing }
    let created = Slot()
    slots[key] = created
    return created
  }
  private func refreshSlot(for request: ReadingChromeRequest?) {
    guard let tab = request?.tab, let depth = request?.depth else { return }
    let target = slot(for: SlotKey(tab: tab, depth: depth))
    var nextHidden = false
    var nextHidesTabs = false
    for active in requests.values where active.tab == tab && active.depth == depth {
      nextHidden = true
      if active.hidesTabs { nextHidesTabs = true }
      if nextHidden && nextHidesTabs { break }
    }
    if target.hidden != nextHidden { target.hidden = nextHidden }
    if target.hidesTabs != nextHidesTabs { target.hidesTabs = nextHidesTabs }
  }
}

struct ReadingNavigationBarVisibility: ViewModifier {
  let owner: AccountRef
  let tab: AppTab
  @Environment(\.readingServices.readingChromeCoordinator) private var coordinator
  @Environment(\.readingKeyboardDepth) private var depth
  func body(content: Content) -> some View {
    #if os(iOS)
      content.toolbarVisibility(
        coordinator?.hides(owner: owner, tab: tab, depth: depth) == true ? .hidden : .visible,
        for: .navigationBar)
    #else
      content
    #endif
  }
}

struct ReadingTabBarVisibility: ViewModifier {
  let owner: AccountRef
  let tab: AppTab
  let depth: Int
  let enabled: Bool
  func body(content: Content) -> some View {
    #if os(iOS)
      content.background {
        // Only the selected tab drives the shared bar; the others would always show it.
        if enabled {
          TabBarVisibilityReader(owner: owner, tab: tab, depth: depth)
            .frame(width: 0, height: 0)
        }
      }
    #else
      content
    #endif
  }
}

#if os(iOS)
  /// Reads the tab-bar slot inside the 0x0 background leaf so toggling it never re-evaluates
  /// `ReadingTabBarVisibility`'s modifier body around the `NavigationStack`.
  private struct TabBarVisibilityReader: View {
    let owner: AccountRef
    let tab: AppTab
    let depth: Int
    @Environment(\.readingServices.readingChromeCoordinator) private var coordinator
    var body: some View {
      TabBarVisibility(
        hidden: coordinator?.hides(owner: owner, tab: tab, depth: depth, tabs: true) == true
      )
    }
  }

  /// SwiftUI's tab bar visibility switches without animation, so the bar jumped away while
  /// reading. UIKit animates the bar and the content's safe area together.
  private struct TabBarVisibility: UIViewControllerRepresentable {
    let hidden: Bool
    func makeUIViewController(context: Context) -> Anchor { Anchor() }
    func updateUIViewController(_ anchor: Anchor, context: Context) {
      anchor.hidden = hidden
      anchor.animated = context.transaction.animation != nil
      anchor.apply()
    }
    static func dismantleUIViewController(_ anchor: Anchor, coordinator: ()) {
      anchor.hidden = false
      anchor.apply()
    }
    final class Anchor: UIViewController {
      var hidden = false
      var animated = false
      /// By the time the anchor is dismantled it may have left the hierarchy, so the bar it
      /// hid is remembered to show it again.
      private weak var host: UITabBarController?
      override func didMove(toParent parent: UIViewController?) {
        super.didMove(toParent: parent)
        if let tabs = tabBarController { host = tabs }
        animated = false
        apply()
      }
      func apply() {
        guard let tabs = tabBarController ?? host, tabs.isTabBarHidden != hidden else { return }
        tabs.setTabBarHidden(hidden, animated: animated)
      }
    }
  }
#endif
