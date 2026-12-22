import Foundation
public import Observation
public import RoostApplication
public import RoostDomain
public import RoostIdentity
import RoostPlatform

/// UI completions belong to the account and activation that started them. Server confirmation
/// survives a cache failure; the notice does not turn that failure into another remote write.
/// Work is busy per list (and per list member), so one write never freezes unrelated rows.
@MainActor @Observable
public final class ListManagementModel {
  private let manager: (any ListManaging)?
  private let reader: TimelineReader
  let owner: AccountRef?
  private var isInvalidated = false
  private var generation = UUID()
  /// Lists with a details, deletion, or creation write in flight; creation uses the empty key.
  public private(set) var busyLists: Set<String> = []
  public private(set) var busyMembers: Set<ListMemberKey> = []
  public var busy: Bool { !busyLists.isEmpty }
  let cooldown = LocalRequestCooldown()
  public private(set) var revision = 0
  public private(set) var summaries: [String: ListSummary] = [:]
  public private(set) var deleted: Set<String> = []
  public private(set) var membership: [String: [UserIdentity: Bool]] = [:]
  public private(set) var addedMembers: [String: [UserRowModel]] = [:]
  public private(set) var error: ListManagementError?
  public private(set) var cacheFailed = false
  private var directoryReadAfter: ContinuousClock.Instant?
  private var memberDirectoryReadAfter: [String: ContinuousClock.Instant] = [:]
  private var listPostsReadAfter: [String: ContinuousClock.Instant] = [:]
  private(set) var pinningReadAfter: ContinuousClock.Instant?
  private(set) var pinningNeedsCheck: ContinuousClock.Instant?
  private enum Change { case creation, details }
  static let creationKey = ""
  public var available: Bool { manager != nil }

  /// Metadata is already projected by confirmList, and removals are filtered from loaded rows.
  /// Creation refreshes owned list directories; confirmed member additions schedule one
  /// confirmation read of that list's member directory once visible. The list's own timeline
  /// reads again after any member change, since its posts follow from who is on the list.
  func readBarrier(for query: QueryIdentity) -> ContinuousClock.Instant? {
    guard query.account == owner?.id else { return nil }
    switch query.timeline {
    case .lists: return directoryReadAfter
    case .userLists: return query.owner == owner?.id.userID ? directoryReadAfter : nil
    case .list: return query.owner.flatMap { listPostsReadAfter[$0] }
    case .listMembers: return query.owner.flatMap { memberDirectoryReadAfter[$0] }
    default: return nil
    }
  }
  func isBusy(_ list: String) -> Bool { busyLists.contains(list) }
  func isBusy(_ list: String, user: UserIdentity) -> Bool {
    busyMembers.contains(ListMemberKey(list: list, user: user))
  }

  public init(manager: (any ListManaging)?, reader: TimelineReader, owner: AccountRef? = nil) {
    self.manager = manager
    self.reader = reader
    self.owner = owner
  }
  package func invalidate() {
    guard !isInvalidated else { return }
    isInvalidated = true
    generation = UUID()
    cooldown.reset()
    busyLists = []
    busyMembers = []
    summaries = [:]
    deleted = []
    membership = [:]
    addedMembers = [:]
    error = nil
    cacheFailed = false
    directoryReadAfter = nil
    memberDirectoryReadAfter = [:]
    listPostsReadAfter = [:]
    pinningReadAfter = nil
    pinningNeedsCheck = nil
  }
  func canManage(_ list: ListSummary, owner: AccountRef) -> Bool {
    !isInvalidated && self.owner == owner && available && !cooldown.waiting
      && !busyLists.contains(list.id) && !deleted.contains(list.id)
      && list.ownerID == owner.id.userID
  }
  func refresh(_ list: String, owner: AccountRef) async -> ListSummary? {
    await perform(owner: owner, key: nil, cacheChanges: false) { manager in
      try await manager.read(list, owner: owner)
    }
  }
  func refreshOwned(_ list: String, owner: AccountRef) async -> ListSummary? {
    await perform(owner: owner, key: nil, cacheChanges: false) { manager in
      let result = try await manager.read(list, owner: owner)
      guard result.ownerID == owner.id.userID else { throw ListManagementError.notOwner }
      return result
    }
  }
  func create(_ details: ListDetails, owner: AccountRef) async -> ListSummary? {
    await perform(owner: owner, key: Self.creationKey, change: .creation) { manager in
      try await manager.create(details, owner: owner)
    }
  }
  func resumeCreation(owner: AccountRef) async -> ListSummary? {
    await perform(owner: owner, key: Self.creationKey, change: .creation) { manager in
      try await manager.resumeCreation(owner: owner)
    }
  }
  func recoverCreation(_ list: String, owner: AccountRef) async -> ListSummary? {
    await perform(owner: owner, key: Self.creationKey, change: .creation) { manager in
      try await manager.recoverCreation(list, owner: owner)
    }
  }
  /// Reads owned lists without re-sending any creation request and recovers the unconfirmed
  /// receipt when a single owned list uniquely matches the attempted creation details.
  public func checkOwnedListsForUncertainCreation(
    matching details: ListDetails, owner: AccountRef
  ) async -> ListSummary? {
    await perform(owner: owner, key: Self.creationKey, change: .creation) { [reader] manager in
      let owned = try await reader.ownedLists(owner: owner)
      let trimmedName = details.name.trimmingCharacters(in: .whitespacesAndNewlines)
      let trimmedDescription = details.description.trimmingCharacters(in: .whitespacesAndNewlines)
      let candidates = owned.filter { item in
        let itemDescription = (item.description ?? "").trimmingCharacters(
          in: .whitespacesAndNewlines)
        let privacyMatches = item.isPrivate.map { $0 == details.isPrivate } ?? true
        return item.ownerID == owner.id.userID
          && item.name.trimmingCharacters(in: .whitespacesAndNewlines) == trimmedName
          && itemDescription == trimmedDescription
          && privacyMatches
      }
      guard candidates.count == 1, let match = candidates.first else {
        throw ListManagementError.uncertainCreation
      }
      return try await manager.recoverCreation(match.id, owner: owner)
    }
  }
  func update(_ list: String, details: ListDetails, owner: AccountRef) async -> ListSummary? {
    await perform(owner: owner, key: list) { manager in
      try await manager.update(list, details: details, owner: owner)
    }
  }
  /// The mark moves at once and returns if X refuses; confirmed additions record the known user
  /// row for immediate member-directory projection and schedule one confirmation read when visible.
  func changeMember(
    _ desired: Bool, user: UserIdentity, list: String, owner: AccountRef,
    profile: UserRowModel? = nil
  ) async {
    let key = ListMemberKey(list: list, user: user)
    guard let manager, !isInvalidated, self.owner == owner, !cooldown.waiting,
      !busyMembers.contains(key), !busyLists.contains(list), !deleted.contains(list)
    else { return }
    let token = generation
    let previous = membership[list]?[user]
    busyMembers.insert(key)
    membership[list, default: [:]][user] = desired
    error = nil
    do {
      let result = try await manager.setMember(desired, user: user, list: list, owner: owner)
      guard current(owner, token) else { return }
      busyMembers.remove(key)
      listPostsReadAfter[list] = .now
      if desired {
        if let profile, profile.id == user {
          var listAdded = addedMembers[list] ?? []
          listAdded.removeAll { $0.id == user }
          listAdded.insert(profile, at: 0)
          addedMembers[list] = listAdded
        }
        memberDirectoryReadAfter[list] = .now
      } else {
        addedMembers[list]?.removeAll { $0.id == user }
        if addedMembers[list]?.isEmpty == true { addedMembers[list] = nil }
      }
      summaries[result.id] =
        summaries[result.id].map { result.keepingMembership(of: $0) }
        ?? result
      do { try await reader.confirmList(result, owner: owner) } catch {
        guard current(owner, token) else { return }
        cacheFailed = true
      }
    } catch {
      guard current(owner, token) else { return }
      busyMembers.remove(key)
      membership[list, default: [:]][user] = previous
      cooldown.record(error)
      self.error = (error as? ListManagementError) ?? .unconfirmed
    }
    revision += 1
  }
  func delete(_ list: String, owner: AccountRef) async -> Bool {
    await remove(list, owner: owner) { manager in
      try await manager.delete(list, owner: owner)
      return true
    }
  }
  private func remove(
    _ list: String, owner: AccountRef, action: (any ListManaging) async throws -> Bool
  ) async -> Bool {
    guard let manager, !isInvalidated, self.owner == owner, !busyLists.contains(list),
      !cooldown.waiting
    else {
      return false
    }
    let token = generation
    busyLists.insert(list)
    error = nil
    do {
      let confirmed = try await action(manager)
      guard current(owner, token) else { return false }
      guard confirmed else {
        busyLists.remove(list)
        return false
      }
      deleted.insert(list)
      summaries[list] = nil
      membership[list] = nil
      addedMembers[list] = nil
      memberDirectoryReadAfter[list] = nil
      do { try await reader.confirmListDeletion(list, owner: owner) } catch {
        guard current(owner, token) else { return false }
        cacheFailed = true
      }
      guard current(owner, token) else { return false }
      busyLists.remove(list)
      pinningNeedsCheck = nil
      pinningReadAfter = .now
      revision += 1
      return true
    } catch {
      guard current(owner, token) else { return false }
      cooldown.record(error)
      self.error = (error as? ListManagementError) ?? .unconfirmed
      busyLists.remove(list)
      // A failed deletion can have changed X's set. Stop automatic checking on a limit or
      // challenge; keep pin edits disabled until a person can request a fresh check.
      let category = ApplicationErrors.category(for: error)
      if category == .rateLimited || category == .challenged {
        pinningNeedsCheck = .now
      } else {
        pinningReadAfter = .now
      }
      revision += 1
      return false
    }
  }
  private func current(_ owner: AccountRef, _ token: UUID) -> Bool {
    !isInvalidated && self.owner == owner && generation == token
  }
  private func perform(
    owner: AccountRef, key: String?, cacheChanges: Bool = true, change: Change = .details,
    action: (any ListManaging) async throws -> ListSummary?
  ) async -> ListSummary? {
    guard let manager, !isInvalidated, self.owner == owner, !cooldown.waiting,
      key.map({ !busyLists.contains($0) }) ?? true
    else {
      return nil
    }
    let token = generation
    if let key { busyLists.insert(key) }
    error = nil
    do {
      let result = try await action(manager)
      guard current(owner, token) else { return nil }
      if let result {
        summaries[result.id] = result
        if cacheChanges, result.ownerID == owner.id.userID {
          do { try await reader.confirmList(result, owner: owner) } catch {
            guard current(owner, token) else { return nil }
            cacheFailed = true
          }
        }
      }
      guard current(owner, token) else { return nil }
      if let key { busyLists.remove(key) }
      if cacheChanges, result != nil {
        if change == .creation { directoryReadAfter = .now }
        revision += 1
      }
      return result
    } catch {
      guard current(owner, token) else { return nil }
      cooldown.record(error)
      self.error = (error as? ListManagementError) ?? .unconfirmed
      if let key { busyLists.remove(key) }
      if cacheChanges { revision += 1 }
      return nil
    }
  }
}

public struct ListMemberKey: Hashable, Sendable {
  let list: String
  let user: UserIdentity
}
