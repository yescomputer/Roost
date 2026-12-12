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
  private nonisolated enum WriteField: Hashable, Sendable {
    case toggle(ExploreSetting)
    case place
  }
  private nonisolated struct WriteOutcome: Sendable {
    let result: PostActionResult<ExploreSettings>
    let recovery: ExplorePlacesRecovery
  }
  @ObservationIgnored private var confirmedValue: ExploreSettings?
  @ObservationIgnored private var optimisticToggles: [ExploreSetting: Bool] = [:]
  @ObservationIgnored private let writes = SerializedWriteQueue<WriteField, WriteOutcome>()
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
    writes.stop()
    generation = UUID()
    confirmedValue = nil
    optimisticToggles = [:]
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
    await writes.submit(
      value, for: .toggle(field),
      publish: { publishPending($0) },
      canSend: {
        self.generation == ticket && self.owner == owner && self.canChange(field.rawValue)
      },
      send: {
        let next = await source.change(field, to: value, owner: owner)
        let recovery = await source.placesRecovery(
          owner: owner, matching: next.value ?? self.confirmedValue)
        return WriteOutcome(result: next, recovery: recovery)
      },
      receive: { apply($0, ticket: ticket, owner: owner) })
  }
  public func select(_ location: ExploreLocation, from selection: ExploreLocationSelection) async {
    guard canChange("places"), !placeBusy, let source, let owner, selection.owner == owner else {
      return
    }
    await performPlace(source: source, owner: owner) {
      await source.select(location, from: selection, owner: owner)
    }
  }
  public func clearPlaces() async {
    guard canChange("places"), !placeBusy, let source, let owner else { return }
    await performPlace(source: source, owner: owner) {
      await source.clearPlaces(owner: owner)
    }
  }
  public func undoPlaces() async {
    guard canRestorePlaces, canChange("places"), let source, let owner else { return }
    await performPlace(source: source, owner: owner) {
      await source.restorePlaces(owner: owner)
    }
  }
  private func performPlace(
    source: any ExploreSettingsChanging,
    owner: AccountRef,
    _ action: @escaping @MainActor () async -> PostActionResult<ExploreSettings>
  ) async {
    guard !isInvalidated, !Task.isCancelled else { return }
    let ticket = generation
    loading = false
    failed = false
    result = nil
    await writes.submit(
      true, for: .place,
      publish: { publishPending($0) },
      canSend: {
        self.generation == ticket && self.owner == owner && self.canChange("places")
      },
      send: {
        let next = await action()
        let recovery = await source.placesRecovery(
          owner: owner, matching: next.value ?? self.confirmedValue)
        return WriteOutcome(result: next, recovery: recovery)
      },
      receive: { apply($0, ticket: ticket, owner: owner) })
  }
  private func publishPending(_ pending: [WriteField: Bool]) {
    var toggles: [ExploreSetting: Bool] = [:]
    var hasPlace = false
    for (field, enabled) in pending {
      switch field {
      case .toggle(let setting): toggles[setting] = enabled
      case .place: hasPlace = true
      }
    }
    optimisticToggles = toggles
    pendingSettings = Set(toggles.keys)
    placeBusy = hasPlace
    republish()
  }
  private func apply(_ outcome: WriteOutcome, ticket: UUID, owner: AccountRef) {
    guard !isInvalidated, generation == ticket, self.owner == owner else { return }
    guard let effective = outcome.result.acceptingSettingsChange() else { return }
    result = effective
    if !effective.dispatched, let duration = effective.localRetryAfter {
      cooldown.record(after: duration)
      writes.discardWaiting()
    }
    placesRecovery =
      effective.requiresSettingsRefresh && outcome.recovery == .available
      ? .awaitingRead : outcome.recovery
    if case .confirmed = effective.outcome, let updated = effective.value,
      accepts(effective.observation, owner: owner)
    {
      confirmedValue = updated
    } else if effective.requiresSettingsRefresh {
      confirmedValue = nil
      writes.discardWaiting()
    }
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
