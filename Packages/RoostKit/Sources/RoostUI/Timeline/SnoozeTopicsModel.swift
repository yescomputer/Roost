import Foundation
public import Observation
public import RoostDomain
public import RoostIdentity

public enum SnoozeTopicsState: Sendable, Equatable { case idle, loading, ready, failed }

@MainActor @Observable
public final class SnoozeTopicsModel {
  public private(set) var topics: [SnoozeTopic] = []
  public private(set) var state: SnoozeTopicsState = .idle
  public let owner: AccountRef?
  public private(set) var isInvalidated = false
  @ObservationIgnored private let source: any SnoozeTopicSource
  @ObservationIgnored private var generation = UUID()

  public init(source: any SnoozeTopicSource, owner: AccountRef? = nil) {
    self.source = source
    self.owner = owner
  }

  public func invalidate() {
    guard !isInvalidated else { return }
    isInvalidated = true
    generation = UUID()
    topics = []
    state = .idle
  }

  /// Every hidden-topics page of the scene shares one model, so a page opened again or rebuilt
  /// keeps the catalog already read for the same account session. Retry and another session read
  /// again; a read that failed or was cancelled leaves nothing to reuse.
  public func loadIfNeeded(owner: AccountRef) async {
    guard !isInvalidated, self.owner == owner, state != .ready else { return }
    await load(owner: owner)
  }

  /// View-lifetime work. Cancelling rejects a late directory, even if a source ignores
  /// cancellation; no stale labels or choices remain visible while loading.
  public func load(owner: AccountRef) async {
    guard !isInvalidated, self.owner == owner else { return }
    let token = UUID()
    generation = token
    topics = []
    state = .loading
    do {
      let result = try await source.read(owner: owner)
      try Task.checkCancellation()
      guard !isInvalidated, token == generation else { return }
      topics = result
      state = .ready
    } catch {
      guard !isInvalidated, token == generation else { return }
      state = Task.isCancelled ? .idle : .failed
    }
  }
}
