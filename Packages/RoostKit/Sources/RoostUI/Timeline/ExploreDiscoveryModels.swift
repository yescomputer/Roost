import Foundation
public import Observation
public import RoostDomain
public import RoostIdentity

@MainActor @Observable public final class ExplorePageModel {
  public let owner: AccountRef?
  public private(set) var value: ExploreOverview?
  public private(set) var selection: ExploreSegment?
  public private(set) var revision: UInt64 = 0
  public private(set) var loading = false
  public private(set) var failed = false
  @ObservationIgnored private var generation = UUID()
  @ObservationIgnored private var observation: RequestObservation?
  public init(owner: AccountRef? = nil) { self.owner = owner }
  public func select(_ id: String) {
    guard let choice = value?.segments.first(where: { $0.id == id }) else { return }
    selection = choice
  }
  public func stop() {
    generation = UUID()
    loading = false
  }
  /// Returning to the page keeps what it read; Refresh and Retry read again.
  public func loadIfNeeded(owner: AccountRef, source: (any ExploreDiscovering)?) async {
    guard value == nil || failed else { return }
    await load(owner: owner, source: source)
  }
  public func load(owner: AccountRef, source: (any ExploreDiscovering)?) async {
    guard self.owner == owner else { return }
    let ticket = UUID()
    generation = ticket
    loading = true
    failed = false
    defer { if generation == ticket { loading = false } }
    do {
      guard let source else { throw ExploreError.unavailable }
      let read = try await source.overview(owner: owner)
      try Task.checkCancellation()
      guard generation == ticket, self.owner == owner,
        accepts(read.observation, owner: owner, previous: observation)
      else { return }
      value = read.value
      revision += 1
      selection =
        read.value.segments.first { $0.id == selection?.id }
        ?? read.value.segments.first { $0.id == read.value.initialID }
      observation = read.observation
    } catch {
      guard generation == ticket, self.owner == owner else { return }
      if !Task.isCancelled { failed = true }
    }
  }
}

@MainActor @Observable public final class NewsStoryModel {
  public let owner: AccountRef?
  public private(set) var storyID: String?
  public private(set) var value: ExploreStory?
  public private(set) var selection: ExploreSegment?
  public private(set) var revision: UInt64 = 0
  public private(set) var loading = false
  public private(set) var failed = false
  @ObservationIgnored private var generation = UUID()
  @ObservationIgnored private var observation: RequestObservation?
  public init(owner: AccountRef? = nil) { self.owner = owner }
  public func select(_ id: String) {
    guard let choice = value?.timelines.first(where: { $0.id == id }) else { return }
    selection = choice
  }
  public func stop() {
    generation = UUID()
    loading = false
  }
  /// Returning to the same story keeps what it read; Refresh and Retry read again.
  public func loadIfNeeded(
    id: String, owner: AccountRef, source: (any ExploreDiscovering)?
  ) async {
    guard storyID != id || value == nil || failed else { return }
    await load(id: id, owner: owner, source: source)
  }
  public func load(id: String, owner: AccountRef, source: (any ExploreDiscovering)?) async {
    guard self.owner == owner else { return }
    if storyID != id {
      value = nil
      selection = nil
      observation = nil
    }
    storyID = id
    let ticket = UUID()
    generation = ticket
    loading = true
    failed = false
    defer { if generation == ticket { loading = false } }
    do {
      guard let source else { throw ExploreError.unavailable }
      let read = try await source.story(id, owner: owner)
      try Task.checkCancellation()
      guard generation == ticket, self.owner == owner, storyID == id, read.value.id == id,
        accepts(read.observation, owner: owner, previous: observation)
      else { return }
      value = read.value
      revision += 1
      selection =
        read.value.timelines.first { $0.id == selection?.id } ?? read.value.timelines.first
      observation = read.observation
    } catch {
      guard generation == ticket, self.owner == owner, storyID == id else { return }
      if !Task.isCancelled { failed = true }
    }
  }
}

@MainActor private func accepts(
  _ next: RequestObservation?, owner: AccountRef, previous: RequestObservation?
) -> Bool {
  guard let next, next.owner == owner else { return false }
  guard let previous else { return true }
  return previous.clock == next.clock && next.sequence > previous.sequence
}

/// The first trends Explore showed this account in this session, for the search page's Explore
/// card. Explore records them as it shows its opening section; the search page only reads them
/// and never asks X for trends itself. A new account gets a new model, and switching away
/// invalidates this one, so another account's trends never show.
@MainActor @Observable public final class ExploreGlanceModel {
  public let owner: AccountRef?
  public private(set) var isInvalidated = false
  /// More than are shown, so a trend the reader hid can be skipped.
  public private(set) var trends: [ExploreTrend.Identity] = []
  static let kept = 6
  static let shown = 3
  public init(owner: AccountRef? = nil) { self.owner = owner }
  public func invalidate() {
    isInvalidated = true
    trends = []
  }
  /// Keeps the first trends of what Explore shows; a page without trends (still loading, or a
  /// section of posts only) keeps what was recorded before.
  public func record(_ shown: [ExploreTrend], owner: AccountRef) {
    guard !isInvalidated, self.owner == owner else { return }
    var seen = Set<ExploreTrend.Identity>()
    var recorded: [ExploreTrend.Identity] = []
    for identity in shown.map(\.identity) where recorded.count < Self.kept {
      guard !identity.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
        seen.insert(identity).inserted
      else { continue }
      recorded.append(identity)
    }
    guard !recorded.isEmpty else { return }
    if trends != recorded { trends = recorded }
  }
  /// The names the card shows for `account`: none for another account's model, and none of the
  /// trends the reader hid.
  public func names(for account: AccountRef, hiding hidden: Set<ExploreTrend.Identity> = [])
    -> [String]
  {
    guard !isInvalidated, owner == account else { return [] }
    return Array(trends.filter { !hidden.contains($0) }.prefix(Self.shown).map(\.name))
  }
}
