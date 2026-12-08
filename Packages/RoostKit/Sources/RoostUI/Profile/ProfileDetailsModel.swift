import Foundation
public import Observation
public import RoostDomain
public import RoostIdentity

struct ProfileReadActivation: Hashable {
  let revision: UInt64
  let active: Bool
  var followed: Bool? = nil
}

/// Only translate a recognized region. Free-form location descriptions stay as supplied.
nonisolated enum ProfileRegionFormat {
  private static let english = Locale(identifier: "en_US")
  static func name(_ value: String, locale: Locale = .current) -> String {
    let input = value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard
      let region = Locale.Region.isoRegions.first(where: {
        $0.identifier.caseInsensitiveCompare(input) == .orderedSame
          || english.localizedString(forRegionCode: $0.identifier)?
            .caseInsensitiveCompare(input) == .orderedSame
      })
    else { return value }
    return locale.localizedString(forRegionCode: region.identifier) ?? value
  }
}

/// A preview count never substitutes for X's explicit total.
public struct FollowingContextSummary: Sendable, Equatable {
  public let names: [String]
  public let total: Int?
  public let visible: Bool
  public init(page: FollowingContextPage, owner: AccountRef, target: UserIdentity) {
    names = page.users.prefix(3).compactMap { patch in
      if case .value(let name) = patch.username { return "@" + name }
      if case .value(let name) = patch.name { return name }
      return nil
    }
    total = page.totalCount
    visible = owner.id.userID != target.userID && !names.isEmpty && total != 0
  }
  public var showsTotal: Bool { total.map { $0 > names.count } == true }
}

/// One bound target and lifecycle. Current cancellation ends loading; an older task cannot.
@MainActor @Observable public final class ProfileReadModel<Value: Sendable & Equatable> {
  public private(set) var value: Value?
  public private(set) var loading = false
  public private(set) var failed = false
  private var generation: UInt64 = 0
  private let fetch: @Sendable () async throws -> Value
  private let merge: (Value, Value?) -> Value
  public init(
    fetch: @escaping @Sendable () async throws -> Value,
    merge: @escaping (Value, Value?) -> Value = { new, _ in new }
  ) {
    self.fetch = fetch
    self.merge = merge
  }
  public func load(active: Bool = true) async {
    guard active else {
      stop()
      return
    }
    generation += 1
    let ticket = generation
    loading = true
    failed = false
    defer { if generation == ticket { loading = false } }
    do {
      let result = try await fetch()
      guard generation == ticket, !Task.isCancelled else { return }
      value = merge(result, value)
    } catch {
      guard generation == ticket else { return }
      failed = !Task.isCancelled
    }
  }
  public func stop() {
    generation += 1
    loading = false
  }
}

/// "Followed by" pages shared per account session and target, like relationship reads: a
/// header rebuilt by section switches, lazy rows or the first page load reuses the confirmed
/// page, and a header leaving the screen does not cancel the shared read. A failure may retry.
@MainActor @Observable public final class ProfileFollowingContexts {
  public private(set) var pages: [FollowTarget: FollowingContextPage] = [:]
  public private(set) var failed: Set<FollowTarget> = []
  public let owner: AccountRef?
  public private(set) var isInvalidated = false
  @ObservationIgnored private var reads: [FollowTarget: Task<Void, Never>] = [:]
  private let source: (any ProfileDetailsReading)?
  public init(source: (any ProfileDetailsReading)?, owner: AccountRef? = nil) {
    self.source = source
    self.owner = owner
  }
  public func invalidate() {
    guard !isInvalidated else { return }
    isInvalidated = true
    for read in reads.values { read.cancel() }
    reads.removeAll()
    pages.removeAll()
    failed.removeAll()
  }
  public func loadIfNeeded(_ target: FollowTarget) {
    guard !isInvalidated, let source, target.owner == owner, pages[target] == nil,
      reads[target] == nil
    else {
      return
    }
    failed.remove(target)
    reads[target] = Task { [weak self] in
      let page = try? await source.followingContext(
        target.user, cursor: nil, owner: target.owner)
      guard let self, !Task.isCancelled, !self.isInvalidated, self.owner == target.owner else {
        return
      }
      self.reads[target] = nil
      if let page { self.pages[target] = page } else { self.failed.insert(target) }
    }
  }
}

/// Shared per account/session/target. The unknown barrier is resolved by an explicit fresh
/// read, before a later user operation. This switch needs no cross-process publication lock.
@MainActor @Observable public final class ProfileRelationsModel {
  public private(set) var values: [FollowTarget: ProfileRelationshipRead] = [:]
  public private(set) var results: [FollowTarget: PostActionResult<ProfileRelationshipRead>] = [:]
  public private(set) var busy: Set<FollowTarget> = []
  public private(set) var failed: Set<FollowTarget> = []
  public private(set) var revision: UInt64 = 0
  public let owner: AccountRef?
  public private(set) var isInvalidated = false
  private var lifecycle = UUID()
  private var generations: [FollowTarget: UInt64] = [:]
  private var orders: [FollowTarget: [RelationshipField: RequestObservation]] = [:]
  private var eligible: Set<FollowTarget> = []
  private var writing: Set<FollowTarget> = []
  private var completeReads: Set<FollowTarget> = []
  @ObservationIgnored private var automaticReads:
    [FollowTarget: (id: UUID, task: Task<Void, Never>)] = [:]
  private let source: (any ProfileRelationshipChanging)?
  private let store: TimelineStore
  public init(
    source: (any ProfileRelationshipChanging)?, store: TimelineStore, owner: AccountRef? = nil
  ) {
    self.source = source
    self.store = store
    self.owner = owner
  }
  public func invalidate() {
    guard !isInvalidated else { return }
    isInvalidated = true
    lifecycle = UUID()
    for read in automaticReads.values { read.task.cancel() }
    automaticReads.removeAll()
    completeReads.removeAll()
    generations.removeAll()
    orders.removeAll()
    values.removeAll()
    results.removeAll()
    busy.removeAll()
    failed.removeAll()
    eligible.removeAll()
    writing.removeAll()
    revision += 1
  }
  public func relationshipChanged(_ target: FollowTarget) {
    guard !isInvalidated, owner == target.owner else { return }
    automaticReads.removeValue(forKey: target)?.task.cancel()
    completeReads.remove(target)
    generations[target, default: 0] += 1
    busy.remove(target)
    // A confirmed follow change invalidates eligibility until a new source relationship read.
    values[target] = nil
    eligible.remove(target)
    revision += 1
  }
  /// A display read belongs to this model, not to a lazy header's appearance task.
  /// Explicit refreshes remain independent fresh reads, including after an unknown write.
  public func refreshIfNeeded(_ target: FollowTarget, followed: Bool?, active: Bool = true) async {
    guard active, !Task.isCancelled, !isInvalidated, owner == target.owner,
      target.user.userID != target.owner.id.userID
    else {
      return
    }
    if let read = automaticReads[target] {
      await read.task.value
      return
    }
    let recovering = failed.contains(target) || results[target]?.outcome == .unknown
    guard source != nil, !busy.contains(target), !writing.contains(target),
      recovering || (followed != false && !completeReads.contains(target))
    else { return }
    let id = UUID()
    let read = Task {
      guard !Task.isCancelled, !isInvalidated, automaticReads[target]?.id == id,
        !busy.contains(target)
      else {
        return
      }
      await refresh(target)
    }
    automaticReads[target] = (id, read)
    await read.value
    if automaticReads[target]?.id == id { automaticReads[target] = nil }
  }
  public func canChange(_ target: FollowTarget, followed: Bool?) -> Bool {
    !isInvalidated && owner == target.owner && followed != false && !busy.contains(target)
      && !failed.contains(target) && eligible.contains(target)
      && values[target]?.value.following == true && values[target]?.value.wantRetweets != nil
      && results[target]?.outcome != .unknown
  }
  private func install(_ result: ProfileRelationshipRead, target: FollowTarget) async throws {
    guard
      result.value.source
        == UserIdentity(provider: target.owner.id.provider, userID: target.owner.id.userID),
      result.value.target == target.user, result.observation?.owner == target.owner
    else { throw OwnershipError.superseded }
    let old = values[target]?.value
    func field(_ incoming: Bool?, old: Bool?, key: RelationshipField) -> Bool? {
      guard let incoming else { return old }
      if let observation = result.observation {
        if let previous = orders[target]?[key], previous.owner == observation.owner,
          previous.clock != observation.clock || previous.sequence > observation.sequence
        {
          return old
        }
        orders[target, default: [:]][key] = observation
      }
      return incoming
    }
    let merged = ProfileRelationship(
      source: result.value.source, target: result.value.target,
      following: field(result.value.following, old: old?.following, key: .following),
      wantRetweets: field(result.value.wantRetweets, old: old?.wantRetweets, key: .wantsReposts))
    // Only the fresh fields reach the shared store; retained values do not acquire a new order.
    values[target] = ProfileRelationshipRead(value: merged, observation: result.observation)
    try await store.applyProfileRelationship(
      result.value, observation: result.observation, account: target.owner)
  }
  public func refresh(_ target: FollowTarget, active: Bool = true) async {
    guard active, !isInvalidated, owner == target.owner, let source, !writing.contains(target)
    else { return }
    generations[target, default: 0] += 1
    let ticket = generations[target]
    let lifecycle = self.lifecycle
    busy.insert(target)
    failed.remove(target)
    eligible.remove(target)
    completeReads.remove(target)
    defer {
      if self.lifecycle == lifecycle, owner == target.owner, generations[target] == ticket {
        busy.remove(target)
      }
    }
    do {
      let result = try await source.relationship(target.user, owner: target.owner, fresh: true)
      guard self.lifecycle == lifecycle, owner == target.owner, generations[target] == ticket,
        !Task.isCancelled
      else { return }
      if result.value.following == true, result.value.wantRetweets != nil {
        eligible.insert(target)
      }
      try await install(result, target: target)
      guard self.lifecycle == lifecycle, owner == target.owner, generations[target] == ticket else {
        return
      }
      if result.value.following != nil, result.value.wantRetweets != nil { results[target] = nil }
      if result.value.following == false
        || (result.value.following != nil && result.value.wantRetweets != nil)
      {
        completeReads.insert(target)
      } else {
        failed.insert(target)
      }
    } catch {
      guard self.lifecycle == lifecycle, owner == target.owner, generations[target] == ticket else {
        return
      }
      if !Task.isCancelled { failed.insert(target) }
    }
  }
  /// The preference shows its new value at once and returns to the earlier one if X refuses.
  public func change(_ enabled: Bool, target: FollowTarget, followed: Bool?) async {
    guard canChange(target, followed: followed), let source, let previous = values[target]
    else { return }
    generations[target, default: 0] += 1
    let ticket = generations[target]
    let lifecycle = self.lifecycle
    busy.insert(target)
    writing.insert(target)
    results[target] = nil
    values[target] = ProfileRelationshipRead(
      value: ProfileRelationship(
        source: previous.value.source, target: previous.value.target,
        following: previous.value.following, wantRetweets: enabled),
      observation: previous.observation)
    defer {
      if self.lifecycle == lifecycle, owner == target.owner {
        writing.remove(target)
        if generations[target] == ticket { busy.remove(target) }
      }
    }
    let result = await source.changeReposts(enabled, target: target.user, owner: target.owner)
    guard self.lifecycle == lifecycle, owner == target.owner, generations[target] == ticket else {
      return
    }
    results[target] = result
    guard case .confirmed = result.outcome else {
      if result.outcome != .unknown { values[target] = previous }
      return
    }
    if let value = result.value {
      do { try await install(value, target: target) } catch {
        if self.lifecycle == lifecycle, owner == target.owner, generations[target] == ticket {
          failed.insert(target)
        }
      }
    }
  }
}
