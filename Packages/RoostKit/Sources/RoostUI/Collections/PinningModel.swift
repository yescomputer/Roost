import Foundation
public import Observation
import RoostApplication
public import RoostDomain
public import RoostIdentity
import RoostPlatform

/// Whole-set changes require a complete remote read begun after the caller asked for one; the
/// session's first read is that request. A confirmed write updates `items` directly, so the next
/// change does not wait for another read. Cached rows alone never authorize a replacement.
@MainActor @Observable
public final class PinningModel {
  private let changer: (any PinnedTimelinesChanging)?
  public private(set) var items: [PinnedTimelineItem] = []
  let owner: AccountRef?
  private(set) var isInvalidated = false
  public private(set) var busy = false
  var confirmation: (target: PinnedTimelineTarget, pinned: Bool)?
  let cooldown = LocalRequestCooldown()
  public var failed = false
  public private(set) var revision = 0
  public private(set) var freshRequests = 0
  private var receipt: TimelineReadReceipt?
  private(set) var requestedAt: ContinuousClock.Instant?
  private(set) var readFailure: TimelineFailure?
  private var operation = UUID()

  public init(changer: (any PinnedTimelinesChanging)?, owner: AccountRef? = nil) {
    self.changer = changer
    self.owner = owner
  }
  public var available: Bool { changer != nil }

  package func invalidate() {
    guard !isInvalidated else { return }
    isInvalidated = true
    operation = UUID()
    cooldown.reset()
    items = []
    receipt = nil
    requestedAt = nil
    readFailure = nil
    busy = false
    confirmation = nil
    failed = false
  }

  func receive(
    _ items: [PinnedTimelineItem], owner: AccountRef, receipt: TimelineReadReceipt?,
    failure: TimelineFailure? = nil
  ) {
    guard !isInvalidated, self.owner == owner else { return }
    self.items = items
    self.receipt = receipt
    if let failure {
      readFailure = failure
    } else if let receipt, let requestedAt, receipt.startedAt >= requestedAt {
      readFailure = nil
    }
  }

  func requireExplicitCheck(now: ContinuousClock.Instant) {
    guard !isInvalidated, owner != nil else { return }
    requestedAt = now
    readFailure = cooldown.waiting ? .localThrottle : .transport
  }

  /// Entries opened during the same pending read share its barrier. Explicit retries and
  /// writes still request a new read, so a pre-write answer cannot authorize a replacement.
  func requestFresh(now: ContinuousClock.Instant = .now, coalescing: Bool = false) {
    guard !isInvalidated, owner != nil, !cooldown.waiting else { return }
    if coalescing, requestedAt != nil, !current, readFailure == nil { return }
    requestedAt = now
    readFailure = nil
    freshRequests += 1
  }

  var current: Bool {
    guard readFailure == nil, let receipt, let requestedAt else { return false }
    return receipt.startedAt >= requestedAt
  }

  var complete: Bool {
    guard receipt?.issues.isEmpty == true, targets.count == items.count else { return false }
    return Set(targets).count == targets.count
  }

  var targets: [PinnedTimelineTarget] { items.compactMap { Self.target($0.route) } }

  static func target(_ route: AppRoute) -> PinnedTimelineTarget? {
    switch route {
    case .list(let id): .list(id)
    case .community(let id): .community(id)
    case .topic(let id): .tag(id)
    default: nil
    }
  }

  func isPinned(_ target: PinnedTimelineTarget) -> Bool { targets.contains(target) }

  func canUnpin(_ target: PinnedTimelineTarget) -> Bool {
    !isInvalidated && available && !busy && !cooldown.waiting && current && complete
      && isPinned(target)
  }

  func canPin(_ target: PinnedTimelineTarget, owner: AccountRef) -> Bool {
    !isInvalidated && self.owner == owner && available && !busy && !cooldown.waiting && current
      && complete && !isPinned(target)
  }

  static func isCurrentDirectoryRead(
    _ receipt: TimelineReadReceipt?, requestedAt: ContinuousClock.Instant?
  ) -> Bool {
    guard let receipt, let requestedAt else { return false }
    return receipt.startedAt >= requestedAt && receipt.issues.isEmpty
  }

  /// The manager supplies an account-owned, ready directory read. Its membership authorizes
  /// candidates here; detail-page buttons retain their own ownership/follow checks.
  func canChangeInManager(
    _ target: PinnedTimelineTarget, pinned: Bool, owner: AccountRef,
    directoryRead: TimelineReadReceipt?, requestedAt: ContinuousClock.Instant?,
    listFollows: ListFollowModel
  ) -> Bool {
    guard self.owner == owner else { return false }
    if case .list(let id) = target, listFollows.isPending(id, owner: owner) { return false }
    if pinned { return canUnpin(target) }
    return Self.isCurrentDirectoryRead(directoryRead, requestedAt: requestedAt)
      && canPin(target, owner: owner)
  }

  /// `title` names the new tab until the pinned directory's next read supplies X's entry.
  func pin(_ target: PinnedTimelineTarget, owner: AccountRef, title: String? = nil) async {
    guard canPin(target, owner: owner) else { return }
    let change: (any PinnedTimelinesChanging) async throws -> Void
    if case .tag = target {
      let updated = targets + [target]
      change = { try await $0.setPinned(updated, owner: owner) }
    } else {
      change = { try await $0.pin(target, owner: owner) }
    }
    if await perform(owner: owner, reportFailure: true, change) {
      if let title {
        items.append(
          PinnedTimelineItem(
            id: "pinned-" + String(describing: target), title: title, route: Self.route(target)))
      }
      confirmation = (target, true)
    }
  }

  func unpin(_ target: PinnedTimelineTarget, owner: AccountRef) async {
    guard canUnpin(target) else { return }
    let rest = targets.filter { $0 != target }
    if await perform(
      owner: owner, reportFailure: true,
      {
        try await $0.setPinned(rest, owner: owner)
      })
    {
      removeLocally(target)
      confirmation = (target, false)
    }
  }

  /// X unpins a list the account stops following; the confirmed unfollow removes it here too.
  func removeLocally(_ target: PinnedTimelineTarget) {
    guard !isInvalidated else { return }
    items.removeAll { Self.target($0.route) == target }
  }

  static func route(_ target: PinnedTimelineTarget) -> AppRoute {
    switch target {
    case .list(let id): .list(id)
    case .community(let id): .community(id)
    case .tag(let id): .topic(id)
    }
  }

  func canReorder(
    _ ordered: [PinnedTimelineTarget], basedOn base: [PinnedTimelineTarget], owner: AccountRef
  ) -> Bool {
    self.owner == owner && available && !busy && !cooldown.waiting && current && complete
      && base == targets
      && ordered.count >= 2 && ordered.count == base.count && Set(ordered) == Set(base)
      && ordered != base
  }

  func reorder(
    _ ordered: [PinnedTimelineTarget], basedOn base: [PinnedTimelineTarget], owner: AccountRef
  ) async -> Bool {
    guard canReorder(ordered, basedOn: base, owner: owner) else { return false }
    guard
      await perform(
        owner: owner, reportFailure: false, { try await $0.setPinned(ordered, owner: owner) })
    else { return false }
    let byTarget = Dictionary(
      items.compactMap { item in Self.target(item.route).map { ($0, item) } },
      uniquingKeysWith: { first, _ in first })
    items = ordered.compactMap { byTarget[$0] }
    return true
  }

  private func perform(
    owner: AccountRef, reportFailure: Bool,
    _ change: (any PinnedTimelinesChanging) async throws -> Void
  ) async -> Bool {
    guard let changer, !isInvalidated, self.owner == owner, !busy else { return false }
    let token = UUID()
    operation = token
    busy = true
    confirmation = nil
    do {
      try await change(changer)
      guard !isInvalidated, self.owner == owner, operation == token else { return false }
      busy = false
      revision += 1
      return true
    } catch {
      guard !isInvalidated, self.owner == owner, operation == token else { return false }
      busy = false
      if reportFailure { failed = true }
      // Limits and challenges stop further requests; other unknown outcomes get one read.
      // None of these paths resends a whole-set write.
      let category = ApplicationErrors.category(for: error)
      if cooldown.record(error) || category == .rateLimited || category == .challenged {
        requireExplicitCheck(now: .now)
      } else {
        requestFresh()
      }
      return false
    }
  }
}

/// A local editing session retains its draft across failed writes and failed refreshes.
@MainActor @Observable
final class PinnedOrderDraft: Identifiable {
  let id = UUID()
  let owner: AccountRef
  private(set) var items: [PinnedTimelineItem] = []
  private(set) var base: [PinnedTimelineTarget]?
  private(set) var confirmed: [PinnedTimelineTarget]?
  private(set) var failed = false
  init(owner: AccountRef) { self.owner = owner }
  var targets: [PinnedTimelineTarget] { items.compactMap { PinningModel.target($0.route) } }
  var hasChanges: Bool { base != nil && confirmed == nil && targets != base }

  func load(_ model: PinningModel) {
    guard model.owner == owner, model.current, model.complete, confirmed == nil else { return }
    items = model.items
    base = model.targets
    failed = false
  }

  func move(from offsets: IndexSet, to destination: Int) {
    guard confirmed == nil, destination >= 0, destination <= items.count,
      offsets.allSatisfy({ items.indices.contains($0) })
    else { return }
    let moved = offsets.sorted().map { items[$0] }
    let insertion = destination - offsets.filter { $0 < destination }.count
    items = items.enumerated().filter { !offsets.contains($0.offset) }.map(\.element)
    items.insert(contentsOf: moved, at: insertion)
  }

  func canSave(_ model: PinningModel) -> Bool {
    guard let base, confirmed == nil else { return false }
    return model.canReorder(targets, basedOn: base, owner: owner)
  }

  func save(_ model: PinningModel) async {
    guard let base, canSave(model) else { return }
    let ordered = targets
    failed = false
    if await model.reorder(ordered, basedOn: base, owner: owner) {
      confirmed = ordered
    } else if model.owner == owner {
      failed = true
    }
  }
}
