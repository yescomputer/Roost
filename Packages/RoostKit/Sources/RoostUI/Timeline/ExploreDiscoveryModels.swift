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
