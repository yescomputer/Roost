import Foundation
import Observation
import RoostDomain
import RoostIdentity
import SwiftUI

/// Identifies one post or embedded quote occurrence within a single reading page.
nonisolated struct TimelineRowStateKey: Hashable, Sendable {
  nonisolated enum Item: Hashable, Sendable {
    case entry(EntryIdentity, child: String)
    case focal(QueryIdentity, AccountRef)
  }

  nonisolated enum Placement: Hashable, Sendable {
    case post(PostIdentity?)
    case quote(PostIdentity?)

    var isPost: Bool {
      if case .post = self { true } else { false }
    }

    var isQuote: Bool {
      if case .quote = self { true } else { false }
    }
  }

  let item: Item
  let placement: Placement

  static func entry(_ entry: EntryIdentity, child: String, placement: Placement) -> Self {
    Self(item: .entry(entry, child: child), placement: placement)
  }

  static func focal(query: QueryIdentity, account: AccountRef, placement: Placement) -> Self {
    Self(item: .focal(query, account), placement: placement)
  }
}

/// Page-scoped storage for transient per-occurrence reading state that must survive cell
/// recycling and scrolling off-screen without sharing state across pages or occurrences.
///
/// The store itself is intentionally not `@Observable`. Each key owns an `@Observable` `Slot`
/// so mutating one occurrence's state only invalidates the view reading that specific slot and
/// property, never the whole page or sibling rows.
@MainActor final class TimelineRowStateStore {
  @MainActor @Observable final class Slot {
    var isTextExpanded = false
    var isMediaWarningRevealed = false
    var selectedMedia: MediaIdentity?
    var isBookmarkRemoved = false
    @ObservationIgnored private var translationStorage: PostTranslationModel?
    @ObservationIgnored fileprivate var lastTouched: UInt64 = 0

    func translation() -> PostTranslationModel {
      if let translationStorage { return translationStorage }
      let created = PostTranslationModel()
      translationStorage = created
      return created
    }

    var existingTranslation: PostTranslationModel? { translationStorage }

    func reset() {
      if isTextExpanded { isTextExpanded = false }
      if isMediaWarningRevealed { isMediaWarningRevealed = false }
      if selectedMedia != nil { selectedMedia = nil }
      if isBookmarkRemoved { isBookmarkRemoved = false }
      translationStorage?.suspend()
      translationStorage = nil
    }
  }

  /// Matches `MediaPlaybackResumeScope.maximumRecords`: one full timeline window (300 entries)
  /// with room for multi-child conversation modules and separate post/quote placements without
  /// evicting active items while scrolling across the page.
  static let maximumSlots = TimelineWindow.maximumItems * 4

  let maximumSlots: Int
  private var slots: [TimelineRowStateKey: Slot] = [:]
  private var touchClock: UInt64 = 0
  /// A row's layout state changed; `byReader` when the reader's own tap changed it (expanding
  /// text, revealing media), which the list animates, rather than a refresh or a preference.
  var onItemLayoutStateChanged: ((_ item: TimelineRowStateKey.Item, _ byReader: Bool) -> Void)?
  /// A hosted row's own content changed its height after the reader's action outside this
  /// store (a vote X confirmed, the current results asked for): the list animates it as it
  /// does `byReader` changes.
  var onReaderContentChanged: ((TimelineRowRenderingIdentity) -> Void)?

  func readerChangedContent(of renderingID: TimelineRowRenderingIdentity) {
    onReaderContentChanged?(renderingID)
  }

  init(maximumSlots: Int = TimelineRowStateStore.maximumSlots) {
    self.maximumSlots = max(1, maximumSlots)
  }

  var count: Int { slots.count }

  func slot(for key: TimelineRowStateKey) -> Slot {
    touchClock &+= 1
    if let existing = slots[key] {
      existing.lastTouched = touchClock
      return existing
    }
    let created = Slot()
    created.lastTouched = touchClock
    slots[key] = created
    evictOldestIfNeeded(keeping: key)
    return created
  }

  func isTextExpanded(for key: TimelineRowStateKey) -> Bool {
    slot(for: key).isTextExpanded
  }

  func setTextExpanded(_ expanded: Bool, for key: TimelineRowStateKey) {
    if !expanded, slots[key] == nil { return }
    let target = slot(for: key)
    if target.isTextExpanded != expanded {
      target.isTextExpanded = expanded
      onItemLayoutStateChanged?(key.item, true)
    }
  }

  func isMediaWarningRevealed(for key: TimelineRowStateKey) -> Bool {
    slot(for: key).isMediaWarningRevealed
  }

  /// Non-allocating lookup for prefetching offscreen rows without creating or evicting slots.
  func existingMediaWarningRevealed(for key: TimelineRowStateKey) -> Bool {
    slots[key]?.isMediaWarningRevealed ?? false
  }

  func setMediaWarningRevealed(
    _ revealed: Bool, for key: TimelineRowStateKey, byReader: Bool = true
  ) {
    if !revealed, slots[key] == nil { return }
    let target = slot(for: key)
    if target.isMediaWarningRevealed != revealed {
      target.isMediaWarningRevealed = revealed
      onItemLayoutStateChanged?(key.item, byReader)
    }
  }

  func selectedMedia(for key: TimelineRowStateKey) -> MediaIdentity? {
    slot(for: key).selectedMedia
  }

  /// Non-allocating lookup for view initializers that seed an initial `ScrollPosition`.
  func existingSelectedMedia(for key: TimelineRowStateKey) -> MediaIdentity? {
    slots[key]?.selectedMedia
  }

  func setSelectedMedia(_ media: MediaIdentity?, for key: TimelineRowStateKey) {
    if media == nil, slots[key] == nil { return }
    let target = slot(for: key)
    if target.selectedMedia != media { target.selectedMedia = media }
  }

  func isBookmarkRemoved(for key: TimelineRowStateKey) -> Bool {
    slot(for: key).isBookmarkRemoved
  }

  func setBookmarkRemoved(_ removed: Bool, for key: TimelineRowStateKey) {
    if !removed, slots[key] == nil { return }
    let target = slot(for: key)
    if target.isBookmarkRemoved != removed {
      target.isBookmarkRemoved = removed
      onItemLayoutStateChanged?(key.item, false)
    }
  }

  func translation(for key: TimelineRowStateKey) -> PostTranslationModel {
    slot(for: key).translation()
  }

  func existingTranslation(for key: TimelineRowStateKey) -> PostTranslationModel? {
    slots[key]?.existingTranslation
  }

  /// Collapses every expanded post body on this page, including rows currently off-screen.
  func collapseAllBodyText() {
    for (key, slot) in slots where key.placement.isPost && slot.isTextExpanded {
      slot.isTextExpanded = false
      onItemLayoutStateChanged?(key.item, false)
    }
  }

  /// Collapses every expanded quoted post on this page, including rows currently off-screen.
  func collapseAllQuoteText() {
    for (key, slot) in slots where key.placement.isQuote && slot.isTextExpanded {
      slot.isTextExpanded = false
      onItemLayoutStateChanged?(key.item, false)
    }
  }

  /// Clears all per-occurrence state and suspends any in-flight inline translation attempts.
  func clear() {
    for slot in slots.values { slot.reset() }
    slots.removeAll()
    touchClock = 0
  }

  private func evictOldestIfNeeded(keeping protected: TimelineRowStateKey) {
    while slots.count > maximumSlots {
      var oldestKey: TimelineRowStateKey?
      var oldestTouch = UInt64.max
      for (key, slot) in slots where key != protected {
        if slot.lastTouched < oldestTouch {
          oldestTouch = slot.lastTouched
          oldestKey = key
        }
      }
      guard let key = oldestKey, let evicted = slots.removeValue(forKey: key) else { break }
      evicted.reset()
    }
  }
}

/// Applies page-wide collapse resets to both mounted and off-screen rows in a dedicated modifier
/// so `TimelinePageView.body` does not subscribe to long-post collapse preferences.
struct TimelineRowStatePolicySync: ViewModifier {
  let rowState: TimelineRowStateStore
  let localSearchRowState: TimelineRowStateStore
  @Environment(\.readingServices.preferences) private var preferences
  @Environment(\.dynamicTypeSize) private var dynamicType

  func body(content: Content) -> some View {
    content
      .onChange(of: preferences?.collapseLongPosts) {
        rowState.collapseAllBodyText()
        localSearchRowState.collapseAllBodyText()
      }
      .onChange(of: preferences?.postLineLimit) {
        rowState.collapseAllBodyText()
        localSearchRowState.collapseAllBodyText()
      }
      .onChange(of: dynamicType.isAccessibilitySize) {
        if dynamicType.isAccessibilitySize {
          rowState.collapseAllQuoteText()
          localSearchRowState.collapseAllQuoteText()
        }
      }
  }
}
