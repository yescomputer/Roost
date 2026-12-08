import Foundation
public import Observation
public import RoostDomain
public import RoostIdentity

@MainActor @Observable public final class ExploreSettingsModel {
  public let owner: AccountRef?
  public private(set) var isInvalidated = false
  public private(set) var value: ExploreSettings?
  public private(set) var loading = false
  public private(set) var pendingSettings: Set<ExploreSetting> = []
  public private(set) var placeBusy = false
  public var busy: Bool { !pendingSettings.isEmpty || placeBusy }
  public private(set) var placesRecovery = ExplorePlacesRecovery.unavailable
  public var canRestorePlaces: Bool { writable && !placeBusy && placesRecovery == .available }
  public private(set) var failed = false
  public private(set) var result: PostActionResult<ExploreSettings>?
  let cooldown: LocalRequestCooldown
  @ObservationIgnored private let source: (any ExploreSettingsChanging)?
  @ObservationIgnored private var generation = UUID()
  @ObservationIgnored private var automaticRead: (id: UUID, task: Task<Void, Never>)?
  @ObservationIgnored private var observation: RequestObservation?
  @ObservationIgnored private var confirmedValue: ExploreSettings?
  @ObservationIgnored private var optimisticToggles: [ExploreSetting: Bool] = [:]
  @ObservationIgnored private var pendingToggleSequences: [ExploreSetting: UInt64] = [:]
  @ObservationIgnored private var nextSequence: UInt64 = 0
  @ObservationIgnored private var writeQueue: Task<Void, Never>?
  public init(source: (any ExploreSettingsChanging)?, owner: AccountRef? = nil) {
    self.source = source
    self.owner = owner
    cooldown = LocalRequestCooldown()
  }
  init(
    source: any ExploreSettingsChanging, cooldown: LocalRequestCooldown, owner: AccountRef? = nil
  ) {
    self.source = source
    self.owner = owner
    self.cooldown = cooldown
  }
  public var writable: Bool {
    !isInvalidated && source != nil && confirmedValue != nil && !loading && !failed
      && !cooldown.waiting && result?.outcome != .unknown
  }
  public func isPending(_ setting: ExploreSetting) -> Bool {
    pendingSettings.contains(setting)
  }
  public func retain(_ owners: Set<AccountRef>) async { await source?.retain(owners) }
  public func canChange(_ key: String) -> Bool {
    writable && source?.writableFields.contains(key) == true
  }
  public var canChooseLocation: Bool {
    canChange("places") && !placeBusy && value?.useCurrentLocation == false
  }
  public func invalidate() {
    guard !isInvalidated else { return }
    isInvalidated = true
    automaticRead?.task.cancel()
    automaticRead = nil
    writeQueue?.cancel()
    writeQueue = nil
    generation = UUID()
    confirmedValue = nil
    optimisticToggles = [:]
    pendingToggleSequences = [:]
    pendingSettings = []
    placeBusy = false
    value = nil
    result = nil
    loading = false
    failed = false
    observation = nil
    placesRecovery = .unavailable
    cooldown.reset()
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
    guard !isInvalidated, let owner, let source, !busy, !cooldown.waiting else { return }
    let ticket = UUID()
    generation = ticket
    loading = true
    failed = false
    // The shown settings stay through a refresh and a failed one; writes wait for a read.
    defer { if generation == ticket { loading = false } }
    do {
      let read = try await source.read(owner: owner, fresh: true)
      let recovery = await source.placesRecovery(owner: owner, matching: read.value)
      try Task.checkCancellation()
      guard generation == ticket, self.owner == owner, accepts(read.observation, owner: owner)
      else { return }
      confirmedValue = read.value
      placesRecovery = recovery
      if read.blocked {
        if result?.outcome != .unknown { result = .init(outcome: .unknown, dispatched: true) }
      } else {
        result = nil
      }
      republish()
    } catch {
      guard generation == ticket, self.owner == owner else { return }
      if !Task.isCancelled {
        failed = true
        cooldown.record(error)
      }
    }
  }
  public func change(_ field: ExploreSetting, to value: Bool) async {
    guard canChange(field.rawValue), let source, let owner else { return }
    let ticket = generation
    nextSequence += 1
    let seq = nextSequence
    optimisticToggles[field] = value
    pendingToggleSequences[field] = seq
    pendingSettings.insert(field)
    republish()
    let previous = writeQueue
    let task = Task { @MainActor [weak self] in
      await previous?.value
      guard let self, !self.isInvalidated, self.generation == ticket, self.owner == owner else {
        return
      }
      guard self.pendingToggleSequences[field] == seq, self.result?.outcome != .unknown,
        !self.cooldown.waiting
      else {
        if self.pendingToggleSequences[field] == seq {
          self.pendingToggleSequences.removeValue(forKey: field)
          self.optimisticToggles.removeValue(forKey: field)
          self.pendingSettings.remove(field)
          self.republish()
        }
        return
      }
      let next = await source.change(field, to: value, owner: owner)
      let recovery = await source.placesRecovery(
        owner: owner, matching: next.value ?? self.confirmedValue)
      guard !self.isInvalidated, self.generation == ticket, self.owner == owner else { return }
      self.result = next
      if !next.dispatched, let duration = next.localRetryAfter {
        self.cooldown.record(after: duration)
      }
      self.placesRecovery = recovery
      if case .confirmed = next.outcome, let updated = next.value,
        self.accepts(next.observation, owner: owner)
      {
        self.confirmedValue = updated
        if self.pendingToggleSequences[field] == seq {
          self.pendingToggleSequences.removeValue(forKey: field)
          self.optimisticToggles.removeValue(forKey: field)
          self.pendingSettings.remove(field)
        }
      } else if next.outcome == .unknown {
        self.confirmedValue = nil
        self.optimisticToggles = [:]
        self.pendingToggleSequences = [:]
        self.pendingSettings = []
      } else if self.pendingToggleSequences[field] == seq {
        self.pendingToggleSequences.removeValue(forKey: field)
        self.optimisticToggles.removeValue(forKey: field)
        self.pendingSettings.remove(field)
      }
      self.republish()
    }
    writeQueue = task
    await task.value
  }
  public func select(_ location: ExploreLocation, from selection: ExploreLocationSelection) async {
    guard canChange("places"), !placeBusy, let source, let owner, selection.owner == owner else {
      return
    }
    await performPlace { await source.select(location, from: selection, owner: owner) }
  }
  public func clearPlaces() async {
    guard canChange("places"), !placeBusy, let source, let owner else { return }
    await performPlace { await source.clearPlaces(owner: owner) }
  }
  public func undoPlaces() async {
    guard canRestorePlaces, canChange("places"), let source, let owner else { return }
    await performPlace { await source.restorePlaces(owner: owner) }
  }
  private func performPlace(
    _ action: @escaping @MainActor () async -> PostActionResult<ExploreSettings>
  ) async {
    guard let owner else { return }
    let ticket = generation
    placeBusy = true
    loading = false
    failed = false
    result = nil
    let previous = writeQueue
    let task = Task { @MainActor [weak self] in
      await previous?.value
      guard let self, !self.isInvalidated, self.generation == ticket, self.owner == owner else {
        return
      }
      defer { if self.generation == ticket { self.placeBusy = false } }
      guard self.result?.outcome != .unknown, !self.cooldown.waiting else { return }
      let next = await action()
      let recovery = await self.source?.placesRecovery(
        owner: owner, matching: next.value ?? self.confirmedValue)
      guard !self.isInvalidated, self.generation == ticket, self.owner == owner else { return }
      self.result = next
      if !next.dispatched, let duration = next.localRetryAfter {
        self.cooldown.record(after: duration)
      }
      self.placesRecovery = recovery ?? .unavailable
      if case .confirmed = next.outcome, let updated = next.value,
        self.accepts(next.observation, owner: owner)
      {
        self.confirmedValue = updated
      } else if next.outcome == .unknown {
        self.confirmedValue = nil
        self.optimisticToggles = [:]
        self.pendingToggleSequences = [:]
        self.pendingSettings = []
      }
      self.republish()
    }
    writeQueue = task
    await task.value
  }
  private func republish() {
    if var base = confirmedValue {
      if let loc = optimisticToggles[.currentLocation] {
        base = base.changing(useCurrentLocation: loc)
      }
      if let trends = optimisticToggles[.personalizedTrends] {
        base = base.changing(usePersonalizedTrends: trends)
      }
      value = base
    } else {
      value = nil
    }
  }
  private func accepts(_ next: RequestObservation?, owner: AccountRef) -> Bool {
    guard let next, next.owner == owner else { return false }
    if let previous = observation {
      guard next.clock == previous.clock, next.sequence > previous.sequence else { return false }
    }
    observation = next
    return true
  }
}

@MainActor @Observable public final class ExploreLocationsModel {
  public private(set) var selection: ExploreLocationSelection?
  public private(set) var loading = false
  public private(set) var failed = false
  public let owner: AccountRef?
  public private(set) var isInvalidated = false
  public private(set) var prefix = ""
  @ObservationIgnored private let source: (any ExploreSettingsChanging)?
  @ObservationIgnored private var generation = UUID()
  public init(source: (any ExploreSettingsChanging)?, owner: AccountRef? = nil) {
    self.source = source
    self.owner = owner
  }
  public func invalidate() {
    guard !isInvalidated else { return }
    isInvalidated = true
    stop()
    selection = nil
  }
  /// Ends the read under way; the last results stay listed until new ones replace them.
  public func stop() {
    generation = UUID()
    loading = false
  }
  public func search(_ prefix: String, owner: AccountRef) async {
    guard !isInvalidated, self.owner == owner else { return }
    self.prefix = prefix
    let ticket = UUID()
    generation = ticket
    loading = true
    failed = false
    defer { if generation == ticket { loading = false } }
    do {
      guard let source else { throw ExploreError.unavailable }
      let result = try await source.locations(prefix: prefix, owner: owner)
      try Task.checkCancellation()
      guard !isInvalidated, generation == ticket, self.owner == owner, self.prefix == prefix,
        result.owner == owner, result.prefix == prefix
      else { return }
      selection = result
    } catch {
      guard !isInvalidated, generation == ticket, self.owner == owner, self.prefix == prefix else {
        return
      }
      if !Task.isCancelled { failed = true }
    }
  }
}
