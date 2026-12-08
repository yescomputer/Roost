import Foundation
public import Observation
public import RoostDomain
public import RoostIdentity

@MainActor @Observable public final class SearchSafetyModel {
  public let owner: AccountRef?
  public private(set) var isInvalidated = false
  public private(set) var value: SearchSafety?
  public private(set) var loading = false
  public private(set) var pendingSettings: Set<SearchSafetySetting> = []
  public var busy: Bool { !pendingSettings.isEmpty }
  public private(set) var failed = false
  public private(set) var result: PostActionResult<SearchSafetyRead>?
  @ObservationIgnored private let source: (any SearchSafetyChanging)?
  @ObservationIgnored private var generation = UUID()
  @ObservationIgnored private var automaticRead: (id: UUID, task: Task<Void, Never>)?
  @ObservationIgnored private var observation: RequestObservation?
  @ObservationIgnored private var confirmedValue: SearchSafety?
  @ObservationIgnored private var optimistic: [SearchSafetySetting: Bool] = [:]
  @ObservationIgnored private var pendingSequences: [SearchSafetySetting: UInt64] = [:]
  @ObservationIgnored private var nextSequence: UInt64 = 0
  @ObservationIgnored private var writeQueue: Task<Void, Never>?
  public var available: Bool { source != nil }
  public var writable: Bool {
    !isInvalidated && confirmedValue != nil && !loading && !failed && result?.outcome != .unknown
  }
  public func isPending(_ setting: SearchSafetySetting) -> Bool {
    pendingSettings.contains(setting)
  }
  public init(source: (any SearchSafetyChanging)?, owner: AccountRef? = nil) {
    self.source = source
    self.owner = owner
  }
  public func stop() { invalidate() }
  public func invalidate() {
    guard !isInvalidated else { return }
    isInvalidated = true
    automaticRead?.task.cancel()
    automaticRead = nil
    writeQueue?.cancel()
    writeQueue = nil
    generation = UUID()
    confirmedValue = nil
    optimistic = [:]
    pendingSequences = [:]
    pendingSettings = []
    value = nil
    observation = nil
    result = nil
    loading = false
    failed = false
  }
  /// Display reads survive view reconstruction; explicit reloads remain fresh.
  public func loadIfNeeded() async {
    guard !Task.isCancelled, !isInvalidated, owner != nil else { return }
    if let read = automaticRead {
      await read.task.value
      return
    }
    guard !loading, !busy, !(confirmedValue != nil && !failed) else { return }
    let id = UUID()
    let task = Task {
      guard !Task.isCancelled, !isInvalidated, automaticRead?.id == id, !loading, !busy else {
        return
      }
      await load()
    }
    automaticRead = (id, task)
    await task.value
    if automaticRead?.id == id { automaticRead = nil }
  }
  public func load() async {
    guard !isInvalidated, let owner, let source, !busy else { return }
    let ticket = UUID()
    generation = ticket
    loading = true
    failed = false
    // The shown settings stay through a refresh and a failed one.
    defer { if generation == ticket { loading = false } }
    do {
      let read = try await source.read(owner: owner, fresh: true)
      guard !isInvalidated, generation == ticket, self.owner == owner else { return }
      try Task.checkCancellation()
      guard install(read, owner: owner) else { return }
      if result?.outcome == .unknown { result = nil }
      republish()
    } catch {
      guard !isInvalidated, generation == ticket, self.owner == owner else { return }
      if !Task.isCancelled { failed = true }
    }
  }
  public func change(_ setting: SearchSafetySetting, enabled: Bool) async {
    guard !isInvalidated, let owner, let source, writable else { return }
    let ticket = generation
    nextSequence += 1
    let seq = nextSequence
    optimistic[setting] = enabled
    pendingSequences[setting] = seq
    pendingSettings.insert(setting)
    republish()
    let previous = writeQueue
    let task = Task { @MainActor [weak self] in
      await previous?.value
      guard let self, !self.isInvalidated, self.generation == ticket, self.owner == owner else {
        return
      }
      guard self.pendingSequences[setting] == seq, self.result?.outcome != .unknown else { return }
      let changed = await source.change(setting, enabled: enabled, owner: owner)
      guard !self.isInvalidated, self.generation == ticket, self.owner == owner else { return }
      self.result =
        Task.isCancelled && changed.dispatched
        ? .init(outcome: .unknown, dispatched: true) : changed
      if case .confirmed = self.result?.outcome, let read = changed.value {
        _ = self.install(read, owner: owner)
        if self.pendingSequences[setting] == seq {
          self.pendingSequences.removeValue(forKey: setting)
          self.optimistic.removeValue(forKey: setting)
          self.pendingSettings.remove(setting)
        }
      } else if self.result?.outcome == .unknown {
        self.confirmedValue = nil
        self.optimistic = [:]
        self.pendingSequences = [:]
        self.pendingSettings = []
      } else if self.pendingSequences[setting] == seq {
        self.pendingSequences.removeValue(forKey: setting)
        self.optimistic.removeValue(forKey: setting)
        self.pendingSettings.remove(setting)
      }
      self.republish()
    }
    writeQueue = task
    await task.value
  }
  private func republish() {
    if var base = confirmedValue {
      for (setting, enabled) in optimistic {
        base = base.changing(setting, enabled: enabled)
      }
      value = base
    } else {
      value = nil
    }
  }
  private func install(_ read: SearchSafetyRead, owner: AccountRef) -> Bool {
    guard let next = read.observation, next.owner == owner else { return false }
    if let observation {
      guard next.clock == observation.clock, next.sequence > observation.sequence else {
        return false
      }
    }
    observation = next
    confirmedValue = read.value
    return true
  }
}
