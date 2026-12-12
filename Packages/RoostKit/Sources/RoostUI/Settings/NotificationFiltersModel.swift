import Foundation
public import Observation
public import RoostDomain
public import RoostIdentity

@MainActor @Observable public final class NotificationFiltersModel {
  public let owner: AccountRef?
  public private(set) var isInvalidated = false
  public private(set) var quality: Bool?
  public private(set) var advanced: AdvancedNotificationFilters?
  public private(set) var loading = false
  public private(set) var qualityPending = false
  public private(set) var pendingAdvancedFields: Set<AdvancedNotificationFilter> = []
  public var busy: Bool { qualityPending || !pendingAdvancedFields.isEmpty }
  /// Either endpoint's last read failed; the other keeps its own toggles.
  public var failed: Bool { qualityFailed || advancedFailed }
  public private(set) var qualityFailed = false
  public private(set) var advancedFailed = false
  public private(set) var outcome: PostActionOutcome?
  public private(set) var dispatched = false
  @ObservationIgnored private let source: (any NotificationSettingsChanging)?
  @ObservationIgnored private var generation = UUID()
  @ObservationIgnored private var automaticRead: (id: UUID, task: Task<Void, Never>)?
  @ObservationIgnored private var observations: [String: RequestObservation] = [:]
  @ObservationIgnored private var confirmedQuality: Bool?
  @ObservationIgnored private var confirmedAdvanced: AdvancedNotificationFilters?
  @ObservationIgnored private var optimisticQuality: Bool?
  @ObservationIgnored private var optimisticAdvanced: [AdvancedNotificationFilter: Bool] = [:]
  @ObservationIgnored private let qualityWrites = ToggleWriteQueue<SingleToggle, Bool>()
  @ObservationIgnored private let advancedWrites =
    ToggleWriteQueue<AdvancedNotificationFilter, AdvancedNotificationFilters>()
  @ObservationIgnored private var qualityUnknown = false
  @ObservationIgnored private var advancedUnknown = false
  public init(source: (any NotificationSettingsChanging)?, owner: AccountRef? = nil) {
    self.source = source
    self.owner = owner
  }
  public var available: Bool { source != nil }
  /// A failed refresh keeps the shown value but writes wait for a successful read; each
  /// endpoint is gated on its own read, so one failing leaves the other's toggles usable.
  public var qualityWritable: Bool {
    !isInvalidated && confirmedQuality != nil && !loading && !qualityFailed && !qualityUnknown
  }
  public var advancedWritable: Bool {
    !isInvalidated && confirmedAdvanced != nil && !loading && !advancedFailed && !advancedUnknown
  }
  public var writable: Bool { qualityWritable && advancedWritable }
  public func isPending(_ field: AdvancedNotificationFilter) -> Bool {
    pendingAdvancedFields.contains(field)
  }
  public func invalidate() {
    guard !isInvalidated else { return }
    isInvalidated = true
    automaticRead?.task.cancel()
    automaticRead = nil
    qualityWrites.stop()
    advancedWrites.stop()
    generation = UUID()
    confirmedQuality = nil
    confirmedAdvanced = nil
    optimisticQuality = nil
    optimisticAdvanced = [:]
    qualityPending = false
    pendingAdvancedFields = []
    qualityUnknown = false
    advancedUnknown = false
    quality = nil
    advanced = nil
    loading = false
    qualityFailed = false
    advancedFailed = false
    outcome = nil
    dispatched = false
    observations = [:]
  }
  public func stop() { invalidate() }
  /// Display reads survive view reconstruction; explicit reloads remain fresh.
  public func loadIfNeeded() async {
    guard !Task.isCancelled, !isInvalidated, owner != nil else { return }
    if let read = automaticRead {
      await read.task.value
      return
    }
    guard !loading, !busy, !(confirmedQuality != nil && confirmedAdvanced != nil && !failed) else {
      return
    }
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
  /// Reads both settings again. The shown values stay until each answer arrives, and each
  /// endpoint stands alone: one failing keeps the other's toggles.
  public func load() async {
    guard !isInvalidated, let source, let owner, !busy else { return }
    let ticket = UUID()
    generation = ticket
    loading = true
    defer { if generation == ticket { loading = false } }
    async let qRead = Self.result { try await source.quality(owner: owner, fresh: true) }
    async let aRead = Self.result { try await source.advanced(owner: owner, fresh: true) }
    let (q, a) = await (qRead, aRead)
    guard generation == ticket, self.owner == owner, !Task.isCancelled else { return }
    switch q {
    case .success(let read):
      qualityFailed = false
      if accepts(read.observation, key: "quality", owner: owner) {
        confirmedQuality = read.value
        qualityUnknown = false
      }
    case .failure: qualityFailed = true
    }
    switch a {
    case .success(let read):
      advancedFailed = false
      if accepts(read.observation, key: "advanced", owner: owner) {
        confirmedAdvanced = read.value
        advancedUnknown = false
      }
    case .failure: advancedFailed = true
    }
    if !failed { outcome = nil }
    republish()
  }
  private nonisolated static func result<Value: Sendable>(
    _ read: @Sendable () async throws -> Value
  ) async -> Result<Value, any Error> {
    do { return .success(try await read()) } catch { return .failure(error) }
  }
  public func changeQuality(_ value: Bool) async {
    guard let owner, let source, qualityWritable else { return }
    let ticket = generation
    await qualityWrites.submit(
      value, for: .value,
      publish: { pending in
        optimisticQuality = pending[.value]
        qualityPending = !pending.isEmpty
        republish()
      },
      send: { await source.changeQuality(value, owner: owner) },
      receive: { result in
        guard !isInvalidated, generation == ticket, self.owner == owner else { return }
        outcome = result.outcome
        dispatched = result.dispatched
        if case .confirmed = result.outcome, let read = result.value,
          accepts(result.observation, key: "quality", owner: owner)
        {
          confirmedQuality = read
        } else if result.requiresSettingsRefresh {
          qualityUnknown = true
          confirmedQuality = nil
          qualityWrites.discardWaiting()
        }
      })
  }
  public func changeAdvanced(_ field: AdvancedNotificationFilter, to value: Bool) async {
    guard let owner, let source, advancedWritable else { return }
    let ticket = generation
    await advancedWrites.submit(
      value, for: field,
      publish: { pending in
        optimisticAdvanced = pending
        pendingAdvancedFields = Set(pending.keys)
        republish()
      },
      send: { await source.changeAdvanced(field, value: value, owner: owner) },
      receive: { result in
        guard !isInvalidated, generation == ticket, self.owner == owner else { return }
        outcome = result.outcome
        dispatched = result.dispatched
        if case .confirmed = result.outcome, let read = result.value,
          accepts(result.observation, key: "advanced", owner: owner)
        {
          confirmedAdvanced = read
        } else if result.requiresSettingsRefresh {
          advancedUnknown = true
          confirmedAdvanced = nil
          advancedWrites.discardWaiting()
        }
      })
  }
  private func republish() {
    quality = optimisticQuality ?? confirmedQuality
    if var base = confirmedAdvanced {
      for (field, value) in optimisticAdvanced {
        base = base.changing(field, to: value)
      }
      advanced = base
    } else {
      advanced = nil
    }
  }
  private func accepts(_ next: RequestObservation?, key: String, owner: AccountRef) -> Bool {
    guard let next, next.owner == owner else { return false }
    if let prior = observations[key] {
      guard next.clock == prior.clock, next.sequence > prior.sequence else { return false }
    }
    observations[key] = next
    return true
  }
}

@MainActor @Observable public final class CommunityNotificationsModel {
  public let owner: AccountRef?
  public private(set) var isInvalidated = false
  public private(set) var communities: [JoinedCommunity] = []
  public private(set) var selected: String?
  public private(set) var setting: CommunityNotificationSettings?
  public private(set) var loading = false
  public private(set) var failed = false
  public private(set) var directoryLoaded = false
  public private(set) var directoryFailed = false
  @ObservationIgnored private var cachedSettings: [String: CommunityNotificationSettings] = [:]
  @ObservationIgnored private var automaticRead:
    (id: UUID, target: String?, task: Task<Void, Never>)?
  @ObservationIgnored private let source: (any NotificationSettingsChanging)?
  @ObservationIgnored private var generation = UUID()
  public init(source: (any NotificationSettingsChanging)?, owner: AccountRef? = nil) {
    self.source = source
    self.owner = owner
  }
  public var available: Bool { source != nil }
  public func invalidate() {
    guard !isInvalidated else { return }
    isInvalidated = true
    automaticRead?.task.cancel()
    automaticRead = nil
    cachedSettings = [:]
    directoryLoaded = false
    directoryFailed = false
    generation = UUID()
    communities = []
    selected = nil
    setting = nil
    loading = false
    failed = false
  }
  public func stop() { invalidate() }
  public func loadIfNeeded(_ id: String? = nil) async {
    guard !Task.isCancelled, !isInvalidated, let owner else { return }
    if let read = automaticRead {
      await read.task.value
      guard !isInvalidated, self.owner == owner, !Task.isCancelled else { return }
      if read.target == id || !directoryLoaded { return }
    }
    if id == nil, directoryLoaded {
      selected = nil
      setting = nil
      failed = false
      return
    }
    if id != nil, !directoryLoaded {
      await loadIfNeeded()
      guard !isInvalidated, self.owner == owner, !Task.isCancelled, directoryLoaded else { return }
    }
    if let id, let value = cachedSettings[id] {
      selected = id
      setting = value
      failed = false
      return
    }
    guard !loading else { return }
    let token = UUID()
    let task = Task {
      guard !Task.isCancelled, !isInvalidated, automaticRead?.id == token, self.owner == owner
      else { return }
      await load(id, refreshDirectory: id == nil)
    }
    automaticRead = (token, id, task)
    await task.value
    if automaticRead?.id == token { automaticRead = nil }
  }
  /// One community's setting reads only that setting; the directory is read on its own.
  public func load(_ id: String? = nil) async {
    await load(id, refreshDirectory: id == nil)
  }
  private func load(_ id: String?, refreshDirectory: Bool) async {
    guard !isInvalidated, let source, let owner else { return }
    let ticket = UUID()
    generation = ticket
    loading = true
    failed = false
    selected = id
    setting = nil
    if let id { cachedSettings[id] = nil }
    if refreshDirectory {
      directoryLoaded = false
      directoryFailed = false
      communities = []
    }
    defer { if generation == ticket { loading = false } }
    do {
      let joined = refreshDirectory ? try await source.joined(owner: owner) : communities
      let settings: CommunityNotificationSettings?
      if let id {
        guard !directoryLoaded || joined.contains(where: { $0.id == id }) else {
          throw NotificationFilterError.unavailable
        }
        settings = try await source.community(id, owner: owner)
      } else {
        settings = nil
      }
      try Task.checkCancellation()
      guard generation == ticket, self.owner == owner, selected == id else { return }
      if refreshDirectory {
        communities = joined
        directoryLoaded = true
        directoryFailed = false
        cachedSettings = cachedSettings.filter { key, _ in joined.contains { $0.id == key } }
      }
      setting = settings
      if let id, settings?.pinnedTweet != nil { cachedSettings[id] = settings }
    } catch {
      guard generation == ticket, self.owner == owner else { return }
      if !Task.isCancelled {
        failed = true
        if refreshDirectory { directoryFailed = true }
      }
    }
  }
}
