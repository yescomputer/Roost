import Foundation
import Observation
public import RoostDomain
import RoostIdentity
import SwiftUI

nonisolated struct DisclosureFilters: Sendable, Equatable {
  var hideAI = false
  var hidePaid = false
  var keepFollowedAI = false
  var keepBookmarkedAI = false

  func hides(_ post: PostRowModel) -> Bool {
    guard let disclosure = post.disclosure, post.author?.id.userID != post.owner.id.userID
    else { return false }
    if hidePaid && disclosure.paidPromotion { return true }
    return hideAI && disclosure.aiGeneratedMedia
      && !(keepFollowedAI && post.author?.followed == true)
      && !(keepBookmarkedAI && post.viewer[.bookmarked] == true)
  }
}

public nonisolated struct ReadingProjectionOptions: Sendable, Equatable {
  public var hideRecommendedFollows: Bool
  public var deduplicate: Bool
  var disclosures = DisclosureFilters()
  var recommendations = HiddenRecommendations()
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
/// Keep the original row's feedback controls. After a refresh the retained controls carry
/// the original action and undo, while a fresh appearance of that post stays hidden.
nonisolated struct HiddenRecommendations: Sendable, Equatable {
  private struct Origin: Hashable, Sendable {
    let entry: String
    let child: String?
  }
  private var origins: [PostIdentity: Set<Origin>] = [:]
  private let query: QueryIdentity?
  private let owner: AccountRef?
  var isEmpty: Bool { origins.isEmpty }
  init() {
    query = nil
    owner = nil
  }
  init(
    states: [FeedbackPosition: FeedbackState], query: QueryIdentity, owner: AccountRef,
    generation: UInt64?
  ) {
    self.owner = owner
    self.query = query
    guard query.timeline == .home, query.sort == "ranked", query.account == owner.id else { return }
    for (position, state) in states {
      // The service pushes only acknowledged choices and pops only acknowledged undos.
      guard position.binding.account == owner, position.binding.query == query,
        let root = state.stack.first, let type = state.tree.actions[root]?.type,
        ["DontLike", "SeeFewer", "NotRelevant"].contains(type), let id = state.subject
      else { continue }
      if origins[id] == nil { origins[id] = [] }
      if position.generation == generation {
        origins[id]?.insert(Origin(entry: position.entryID, child: position.childID))
      }
    }
  }
  func hides(_ post: PostRowModel, entry: EntryIdentity, child: String) -> Bool {
    guard entry.query == query, post.owner == owner, let id = post.id, let controls = origins[id]
    else { return false }
    return !controls.contains {
      $0.entry == entry.entryID && ($0.child == nil || $0.child == child)
    }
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
      guard let row = Self.filter(original, options: options) else { continue }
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
    let shown = Self.mergingNeighbours(rows) { aliases[$0] = $1 }
    // An earlier duplicate may have been merged into a row that has now gone too.
    if shown.count != rows.count, options.deduplicate {
      for (entry, target) in aliases { if let next = aliases[target] { aliases[entry] = next } }
    }
    self.rows = shown
    self.aliases = aliases
  }
  /// After an own reply the feed sends the original post again, as part of the conversation
  /// right beside its plain row. The conversation says everything the plain row did, so the
  /// plain row goes; appearances further apart follow the duplicate setting above.
  private static func mergingNeighbours(
    _ rows: [TimelineEntryRow], alias: (_ entry: String, _ target: String) -> Void
  ) -> [TimelineEntryRow] {
    func conversation(_ index: Int, contains id: PostIdentity) -> Bool {
      guard rows.indices.contains(index), rows[index].children.count > 1 else { return false }
      return rows[index].children.contains {
        if case .post(let post) = $0.content { return post.available && post.id == id }
        return false
      }
    }
    var hidden: IndexSet = []
    for (index, row) in rows.enumerated() {
      guard !row.preservesContext, !row.pinned, row.windowGaps.isEmpty, row.children.count == 1,
        case .post(let post) = row.children[0].content, post.available, let id = post.id
      else { continue }
      let neighbour = [index - 1, index + 1].first { conversation($0, contains: id) }
      guard let neighbour else { continue }
      hidden.insert(index)
      alias(row.id.entryID, rows[neighbour].id.entryID)
    }
    guard !hidden.isEmpty else { return rows }
    return rows.enumerated().filter { !hidden.contains($0.offset) }.map(\.element)
  }
  private static func filter(_ row: TimelineEntryRow, options: ReadingProjectionOptions)
    -> TimelineEntryRow?
  {
    let hidden = options.hiddenPostTypes
    guard
      !hidden.isEmpty || options.disclosures.hideAI || options.disclosures.hidePaid
        || !options.recommendations.isEmpty
    else {
      return row
    }
    let children = row.children.filter { child in
      guard case .post(let post) = child.content, post.available else { return true }
      if options.recommendations.hides(post, entry: row.id, child: child.id) { return false }
      if options.disclosures.hides(post) { return false }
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
      unread: row.unread, purpose: row.purpose, moduleTitle: row.moduleTitle,
      connectsPeople: row.connectsPeople, preservesContext: row.preservesContext,
      windowGaps: gaps, notificationSources: row.notificationSources,
      focalChildID: row.focalChildID.flatMap { ids.contains($0) ? $0 : nil })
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
  private var coastDirection: Double = 0
  mutating func reset() { self = Self() }
  mutating func scrollPhaseChanged(coasting: Bool, velocity: Double? = nil) {
    if !coasting {
      coastDirection = 0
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
    // Elastic travel outside the content is not a new reading direction. Bar animations deliver
    // inset changes flagged via `layoutChanged`; ignore every changed layout sample.
    let offset = min(offset, scrollableDistance)
    if layoutChanged {
      lastOffset = offset
      distance = 0
      return
    }
    guard userScrolling else {
      lastOffset = offset
      distance = 0
      return
    }
    // Unmeasured cells self-sizing near the bottom can shrink `scrollableDistance` during a
    // flick. Compare both samples inside the current range so a shrinking bottom is not a reversal.
    let delta = offset - min(lastOffset ?? offset, scrollableDistance)
    lastOffset = offset
    if delta == 0 { return }
    if coasting {
      if coastDirection == 0 { coastDirection = delta > 0 ? 1 : -1 }
      // Elastic settling and self-sizing height corrections can reverse the offset during the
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
    }
  }
}

/// Scroll-driven chrome, pinning, and entity-title state owned per page.
/// Kept off `TimelinePageView`'s `@State` so toggling these flags updates only the leaf
/// modifiers and overlays that render them instead of re-evaluating the entire timeline body.
@MainActor @Observable final class TimelineScrollSurfaceState {
  var chromeHidden = false
  var sectionControlsPinned = false
  var headerScrolledOut = false
}

struct ReadingChromeVisibility: ViewModifier {
  let page: UUID
  let owner: AccountRef
  let surface: TimelineScrollSurfaceState
  let supportsChrome: Bool
  let active: Bool
  @Environment(\.readingServices.readingChromeCoordinator) private var coordinator
  @Environment(\.readingKeyboardTab) private var tab
  @Environment(\.readingKeyboardDepth) private var depth
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  private var request: ReadingChromeRequest {
    ReadingChromeRequest(
      page: page, owner: owner, tab: tab, depth: depth,
      hidden: supportsChrome && surface.chromeHidden && active && !reduceMotion, active: active)
  }
  func body(content: Content) -> some View {
    content
      .onChange(of: request, initial: true) { old, new in
        // The bars slide with the reading direction instead of jumping, with motion, the
        // pace of the tab bar shrinking beside them.
        if old.hidden != new.hidden, !reduceMotion {
          withAnimation(ReadingStyle.motion(reduced: reduceMotion)) {
            coordinator?.update(new, replacing: old)
          }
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
  func hides(owner: AccountRef, tab: AppTab, depth: Int) -> Bool {
    guard owner == self.owner else { return false }
    return slot(for: SlotKey(tab: tab, depth: depth)).hidden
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
    let nextHidden = requests.values.contains { $0.tab == tab && $0.depth == depth }
    if target.hidden != nextHidden { target.hidden = nextHidden }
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
