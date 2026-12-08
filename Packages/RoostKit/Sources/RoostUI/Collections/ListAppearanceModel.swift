public import Foundation
public import Observation
public import RoostDomain
public import RoostIdentity

@MainActor @Observable public final class ListAppearanceModel {
  public struct State: Sendable, Equatable {
    public var value: ListAppearance?
    public var observation: RequestObservation?
    public var muteResult: PostActionResult<ListAppearanceRead>?
    public var bannerResult: PostActionResult<ListAppearanceRead>?
    public var pending: ListBannerReceipt?
    public var failed = false
  }
  public let owner: AccountRef?
  public private(set) var isInvalidated = false
  public private(set) var states: [String: State] = [:]
  public private(set) var busy: Set<String> = []
  public private(set) var revision: UInt64 = 0
  public let files: (any ListBannerFileStoring)?
  public var fileCleanupFailed: Bool
  @ObservationIgnored private let muting: (any ListMuting)?
  @ObservationIgnored private let banners: (any ListBannerChanging)?
  @ObservationIgnored private var generation = UUID()
  @ObservationIgnored private var tickets: [String: UUID] = [:]
  @ObservationIgnored private var reads: [String: Task<ListAppearanceRead?, Never>] = [:]
  public init(
    muting: (any ListMuting)?, banners: (any ListBannerChanging)?,
    files: (any ListBannerFileStoring)? = nil, fileCleanupFailed: Bool = false,
    owner: AccountRef? = nil
  ) {
    self.muting = muting
    self.banners = banners
    self.files = files
    self.fileCleanupFailed = fileCleanupFailed
    self.owner = owner
  }
  public var available: Bool { muting != nil }
  public func stop() { invalidate() }
  public func invalidate() {
    guard !isInvalidated else { return }
    isInvalidated = true
    generation = UUID()
    for task in reads.values { task.cancel() }
    reads = [:]
    states = [:]
    busy = []
    tickets = [:]
    revision &+= 1
  }
  public func canMute(_ id: String) -> Bool {
    !isInvalidated && owner != nil && muting != nil && states[id]?.value?.muting != nil
      && !busy.contains(id) && states[id]?.failed != true
      && states[id]?.muteResult?.outcome != .unknown
  }
  public func canBanner(_ id: String) -> Bool {
    guard !isInvalidated, let owner else { return false }
    return banners != nil && states[id]?.value?.list.ownerID == owner.id.userID
      && states[id]?.value?.banner != nil && !busy.contains(id) && states[id]?.pending == nil
      && states[id]?.failed != true
      && states[id]?.bannerResult?.outcome != .unknown
  }
  public func loadIfNeeded(_ id: String, owner: AccountRef) async {
    guard !Task.isCancelled, !isInvalidated, self.owner == owner else { return }
    if let state = states[id], !state.failed, state.value?.muting != nil,
      banners == nil || state.value?.banner != nil
    {
      return
    }
    _ = await load(id, owner: owner)
  }
  /// Header and editor share an in-progress read. Completed values are not used as a new read.
  @discardableResult
  public func load(_ id: String, owner: AccountRef) async -> ListAppearanceRead? {
    guard !isInvalidated, self.owner == owner, muting != nil else { return nil }
    if let task = reads[id] {
      let value = await task.value
      return !isInvalidated && self.owner == owner && !Task.isCancelled ? value : nil
    }
    guard !busy.contains(id) else { return nil }
    let ticket = UUID()
    tickets[id] = ticket
    let generation = generation
    busy.insert(id)
    // The shown settings stay through a refresh and a failed one; writes wait for a read.
    states[id, default: State()].failed = false
    let task = Task { await read(id, owner: owner, ticket: ticket, generation: generation) }
    reads[id] = task
    defer {
      if self.generation == generation, tickets[id] == ticket {
        busy.remove(id)
        reads[id] = nil
      }
    }
    let value = await task.value
    return !isInvalidated && self.owner == owner && !Task.isCancelled ? value : nil
  }
  private func read(_ id: String, owner: AccountRef, ticket: UUID, generation: UUID) async
    -> ListAppearanceRead?
  {
    guard let muting else { return nil }
    do {
      let read = try await muting.read(id, owner: owner, fresh: true)
      var pending = try await banners?.pending(listID: id, owner: owner)
      var latest = read
      if pending != nil, let banners {
        latest = try await banners.read(id, owner: owner, fresh: true)
        pending = try await banners.pending(listID: id, owner: owner)
      }
      guard self.generation == generation, tickets[id] == ticket, self.owner == owner else {
        return nil
      }
      try Task.checkCancellation()
      guard install(latest, id: id, owner: owner) else {
        states[id, default: State()].failed = true
        return nil
      }
      states[id, default: State()].pending = pending
      if latest.value.muting != nil { states[id]?.muteResult = nil }
      if pending == nil { states[id]?.bannerResult = nil }
      states[id]?.failed = false
      return latest
    } catch {
      guard self.generation == generation, tickets[id] == ticket, self.owner == owner else {
        return nil
      }
      if !Task.isCancelled { states[id, default: State()].failed = true }
      return nil
    }
  }
  /// The setting shows its new value at once; X's `"Done"` keeps it, a refusal restores it.
  public func changeMuting(_ enabled: Bool, id: String) async {
    guard let owner, let muting, canMute(id), let previous = states[id]?.value else { return }
    let ticket = UUID()
    tickets[id] = ticket
    let generation = generation
    busy.insert(id)
    defer { if self.generation == generation, tickets[id] == ticket { busy.remove(id) } }
    states[id]?.muteResult = nil
    states[id]?.value = ListAppearance(
      list: previous.list, muting: enabled, banner: previous.banner)
    let result = await muting.changeMuting(enabled, listID: id, owner: owner)
    guard self.generation == generation, tickets[id] == ticket, self.owner == owner else { return }
    states[id, default: State()].muteResult =
      Task.isCancelled && result.dispatched ? .init(outcome: .unknown, dispatched: true) : result
    switch states[id]?.muteResult?.outcome {
    case .unknown: states[id]?.value = nil
    case .confirmed: if let read = result.value { install(read, id: id, owner: owner) }
    default: states[id]?.value = previous
    }
    revision &+= 1
  }
  public func changeBanner(_ file: URL?, id: String) async {
    guard let owner, let banners, canBanner(id) else { return }
    let ticket = UUID()
    tickets[id] = ticket
    let generation = generation
    busy.insert(id)
    defer { if self.generation == generation, tickets[id] == ticket { busy.remove(id) } }
    let result = await banners.changeBanner(file, listID: id, owner: owner)
    guard self.generation == generation, tickets[id] == ticket, self.owner == owner else { return }
    states[id, default: State()].bannerResult =
      Task.isCancelled && result.dispatched ? .init(outcome: .unknown, dispatched: true) : result
    if states[id]?.bannerResult?.outcome == .unknown { states[id]?.value = nil }
    do {
      let pending = try await banners.pending(listID: id, owner: owner)
      guard self.generation == generation, tickets[id] == ticket, self.owner == owner else {
        return
      }
      states[id]?.pending = pending
    } catch {
      guard self.generation == generation, tickets[id] == ticket, self.owner == owner else {
        return
      }
      states[id]?.failed = true
      states[id]?.bannerResult = .init(outcome: .unknown, dispatched: result.dispatched)
    }
    guard self.generation == generation, tickets[id] == ticket, self.owner == owner else { return }
    if case .confirmed = states[id]?.bannerResult?.outcome, let read = result.value {
      install(read, id: id, owner: owner)
    }
  }
  public func useCurrent(id: String) async {
    guard !isInvalidated, let owner, let banners, !busy.contains(id) else { return }
    let ticket = UUID()
    tickets[id] = ticket
    let generation = generation
    busy.insert(id)
    defer { if self.generation == generation, tickets[id] == ticket { busy.remove(id) } }
    do {
      let read = try await banners.useCurrent(listID: id, owner: owner)
      guard self.generation == generation, tickets[id] == ticket, self.owner == owner else {
        return
      }
      try Task.checkCancellation()
      install(read, id: id, owner: owner)
      states[id]?.pending = nil
      states[id]?.bannerResult = nil
    } catch {
      guard self.generation == generation, tickets[id] == ticket, self.owner == owner else {
        return
      }
      if !Task.isCancelled { states[id, default: State()].failed = true }
    }
  }
  @discardableResult
  private func install(_ read: ListAppearanceRead, id: String, owner: AccountRef) -> Bool {
    guard read.value.list.id == id, let next = read.observation, next.owner == owner else {
      return false
    }
    var state = states[id] ?? State()
    if let old = state.observation {
      guard old.clock == next.clock, next.sequence > old.sequence else { return false }
    }
    let old = state.value
    state.value = ListAppearance(
      list: read.value.list, muting: read.value.muting ?? old?.muting,
      banner: read.value.banner ?? old?.banner)
    state.observation = next
    states[id] = state
    revision &+= 1
    return true
  }
}
