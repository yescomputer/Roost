public import Foundation
public import Observation
public import RoostAppleBridges
public import RoostDomain
public import RoostIdentity

@MainActor @Observable
public final class CustomTimelinesModel {
  public let owner: AccountRef?
  public private(set) var isInvalidated = false
  public private(set) var sources: [CustomTimelineSource] = []
  public private(set) var loaded = false
  public private(set) var busy = false
  public private(set) var failed = false
  public let syntheticCandidates:
    (@Sendable (WebTimelineSnifferPreset) -> [SniffedTimelineCandidate])?

  private let store: (any CustomTimelineSourceStoring)?
  private let previewer: (any CustomTimelinePreviewing)?
  private var loadTask: Task<Void, Never>?

  public init(
    store: (any CustomTimelineSourceStoring)?,
    previewer: (any CustomTimelinePreviewing)?,
    syntheticCandidates: (@Sendable (WebTimelineSnifferPreset) -> [SniffedTimelineCandidate])? =
      nil,
    owner: AccountRef? = nil
  ) {
    self.store = store
    self.previewer = previewer
    self.syntheticCandidates = syntheticCandidates
    self.owner = owner
    if let owner {
      loadTask = Task { [weak self] in
        await self?.reload(for: owner)
      }
    }
  }

  public var available: Bool { store != nil && previewer != nil }

  public func invalidate() {
    guard !isInvalidated else { return }
    isInvalidated = true
    loadTask?.cancel()
    loadTask = nil
    sources = []
    loaded = false
    busy = false
    failed = false
  }

  public func reload(for target: AccountRef? = nil) async {
    guard !isInvalidated, let expected = target ?? owner, owner == expected, let store else {
      if !isInvalidated { loaded = true }
      return
    }
    do {
      let list = try await store.list(owner: expected)
      guard !Task.isCancelled, !isInvalidated, owner == expected else { return }
      sources = list
      loaded = true
      failed = false
    } catch {
      guard !Task.isCancelled, !isInvalidated, owner == expected else { return }
      loaded = true
      failed = true
    }
  }

  public func sources(owner expected: AccountRef) -> [CustomTimelineSource] {
    guard !isInvalidated, owner == expected else { return [] }
    return sources
  }

  public func source(id: UUID, owner expected: AccountRef) -> CustomTimelineSource? {
    sources(owner: expected).first { $0.id == id }
  }

  public func pinnedItems(owner expected: AccountRef) -> [PinnedTimelineItem] {
    sources(owner: expected)
      .filter(\.pinnedToHome)
      .map { source in
        PinnedTimelineItem(
          id: source.homePinID,
          title: source.title,
          route: .customTimeline(source.id))
      }
  }

  public func preview(_ candidate: SniffedTimelineCandidate, owner expected: AccountRef)
    async throws -> SniffedTimelinePreview
  {
    guard !isInvalidated, owner == expected, let previewer else {
      throw CustomTimelineSourceError.wrongAccount
    }
    return try await previewer.preview(candidate, owner: expected)
  }

  @discardableResult
  public func create(
    from candidate: SniffedTimelineCandidate, title: String, pinnedToHome: Bool,
    owner expected: AccountRef
  ) async throws -> CustomTimelineSource {
    guard !isInvalidated, owner == expected, let store else {
      throw CustomTimelineSourceError.wrongAccount
    }
    busy = true
    defer { if !isInvalidated, owner == expected { busy = false } }
    let created = try CustomTimelineSource(
      account: expected.id, title: title, candidate: candidate, pinnedToHome: pinnedToHome)
    let saved = try await store.save(created, owner: expected)
    guard !isInvalidated, owner == expected else { throw CustomTimelineSourceError.wrongAccount }
    if let index = sources.firstIndex(where: { $0.id == saved.id }) {
      sources[index] = saved
    } else {
      sources.append(saved)
    }
    failed = false
    return saved
  }

  public func setPinned(id: UUID, pinned: Bool, owner expected: AccountRef) async {
    guard !isInvalidated, owner == expected, let store, !busy else { return }
    busy = true
    defer { if !isInvalidated, owner == expected { busy = false } }
    do {
      let updated = try await store.setPinned(id: id, pinned: pinned, owner: expected)
      guard !isInvalidated, owner == expected else { return }
      if let index = sources.firstIndex(where: { $0.id == id }) {
        sources[index] = updated
      }
      failed = false
    } catch {
      if !isInvalidated, owner == expected { failed = true }
    }
  }

  public func rename(id: UUID, title: String, owner expected: AccountRef) async throws {
    guard !isInvalidated, owner == expected, let store else {
      throw CustomTimelineSourceError.wrongAccount
    }
    busy = true
    defer { if !isInvalidated, owner == expected { busy = false } }
    let updated = try await store.rename(id: id, title: title, owner: expected)
    guard !isInvalidated, owner == expected else { return }
    if let index = sources.firstIndex(where: { $0.id == id }) {
      sources[index] = updated
    }
    failed = false
  }

  public func delete(id: UUID, owner expected: AccountRef) async {
    guard !isInvalidated, owner == expected, let store, !busy else { return }
    busy = true
    defer { if !isInvalidated, owner == expected { busy = false } }
    do {
      try await store.delete(id: id, owner: expected)
      guard !isInvalidated, owner == expected else { return }
      sources.removeAll { $0.id == id }
      failed = false
    } catch {
      if !isInvalidated, owner == expected { failed = true }
    }
  }
}
