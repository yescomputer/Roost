import Foundation
import Observation
import RoostDomain
import RoostIdentity

/// Unfiltered base member identities loaded by `.listMembers`, scoped to one list and account
/// session so switching lists, accounts, or sessions cannot leak stale membership.
nonisolated struct ListKnownMembers: Equatable, Sendable {
  let list: String
  let owner: AccountRef
  let members: Set<UserIdentity>

  init(list: String, owner: AccountRef, members: Set<UserIdentity> = []) {
    self.list = list
    self.owner = owner
    self.members = members
  }

  func contains(_ user: UserIdentity, list: String, owner: AccountRef) -> Bool {
    self.list == list && self.owner == owner && members.contains(user)
  }
}

/// Shared observable container for the loaded member directory's unfiltered base IDs.
/// The member directory updates this without reading it, so publishing loaded members updates
/// Suggested and Find without invalidating `ListMembersView` or the directory itself.
@MainActor @Observable
final class ListKnownMembersStore {
  private(set) var snapshot: ListKnownMembers?

  func update(_ next: ListKnownMembers) {
    guard snapshot != next else { return }
    snapshot = next
  }

  func clear(list: String, owner: AccountRef) {
    update(ListKnownMembers(list: list, owner: owner))
  }
}

/// Bounded two-level memo and pure helpers for `ListMembersView`, `ListPeopleResults`, and
/// `ListMembershipSheet`.
nonisolated struct ListPeopleProjection: Sendable {
  nonisolated struct BaseKey: Equatable, Sendable {
    let query: QueryIdentity
    let owner: AccountRef
    let list: String
    let memberDirectory: Bool
    let owns: Bool
    let rowsRevision: UInt64
    let renderingID: UUID
  }

  nonisolated struct Result: Equatable, Sendable {
    let visible: [UserRowModel]
    let knownMembers: ListKnownMembers?
  }

  private nonisolated struct VisibleKey: Equatable, Sendable {
    let base: BaseKey
    let localSearch: String
    let removedMembers: Set<UserIdentity>
    let addedMembers: [UserRowModel]
  }

  private var baseMemo: (key: BaseKey, users: [UserRowModel], knownMembers: ListKnownMembers?)?
  private var visibleMemo: (key: VisibleKey, visible: [UserRowModel])?

  /// Returns membership overrides for `list` only when `managerOwner` matches `owner`.
  static func overrides(
    for list: String,
    owner: AccountRef,
    managerOwner: AccountRef?,
    membership: [String: [UserIdentity: Bool]]
  ) -> [UserIdentity: Bool]? {
    managerOwner == owner ? membership[list] : nil
  }

  /// Returns confirmed added member rows for `list` only when `managerOwner` matches `owner`
  /// and each user's current override is still `true` (excluding removals and rollbacks).
  static func addedMembers(
    for list: String,
    owner: AccountRef,
    managerOwner: AccountRef?,
    added: [String: [UserRowModel]],
    overrides: [UserIdentity: Bool]?
  ) -> [UserRowModel] {
    guard managerOwner == owner, let users = added[list], !users.isEmpty, let overrides else {
      return []
    }
    var result: [UserRowModel] = []
    result.reserveCapacity(users.count)
    var seen: Set<UserIdentity> = []
    for user in users where overrides[user.id] == true && seen.insert(user.id).inserted {
      result.append(user)
    }
    return result
  }

  /// Resolves membership for Suggested / Find rows. Explicit overrides win over loaded directory
  /// evidence, while rolled-back (`nil`) overrides fall back to `knownMembers`.
  static func isMember(
    _ user: UserIdentity,
    list: String,
    owner: AccountRef,
    overrides: [UserIdentity: Bool]?,
    knownMembers: ListKnownMembers?
  ) -> Bool {
    overrides?[user] ?? (knownMembers?.contains(user, list: list, owner: owner) == true)
  }

  static func matches(_ user: UserRowModel, localSearch: String) -> Bool {
    user.name.localizedStandardContains(localSearch)
      || user.username?.localizedStandardContains(localSearch) == true
  }

  /// Resolves visible users and (for `.listMembers`) unfiltered base member IDs:
  /// - Level 1 caches extracted `.user` rows and `knownMembers` by `baseKey`.
  /// - Level 2 caches filtered display rows by `localSearch`, explicit `false` removals, and
  ///   confirmed local additions (deduplicated against server rows so server data wins once
  ///   present while read lag never flashes confirmed members away).
  mutating func resolve(
    baseKey: BaseKey,
    localSearch: String,
    overrides: [UserIdentity: Bool]?,
    addedMembers: [UserRowModel] = [],
    rows: () -> [TimelineEntryRow],
    matches: (UserRowModel, String) -> Bool = Self.matches
  ) -> Result {
    let baseUsers: [UserRowModel]
    let knownMembers: ListKnownMembers?
    if let cached = baseMemo, cached.key == baseKey {
      baseUsers = cached.users
      knownMembers = cached.knownMembers
    } else if baseKey.owns {
      let sourceRows = rows()
      var users: [UserRowModel] = []
      users.reserveCapacity(sourceRows.count)
      var memberIDs: Set<UserIdentity> = []
      if baseKey.memberDirectory { memberIDs.reserveCapacity(sourceRows.count) }
      for row in sourceRows {
        for child in row.children {
          if case .user(let user) = child.content {
            users.append(user)
            if baseKey.memberDirectory { memberIDs.insert(user.id) }
          }
        }
      }
      baseUsers = users
      knownMembers =
        baseKey.memberDirectory
        ? ListKnownMembers(list: baseKey.list, owner: baseKey.owner, members: memberIDs)
        : nil
      baseMemo = (baseKey, baseUsers, knownMembers)
    } else {
      baseUsers = []
      knownMembers =
        baseKey.memberDirectory
        ? ListKnownMembers(list: baseKey.list, owner: baseKey.owner)
        : nil
      baseMemo = (baseKey, baseUsers, knownMembers)
    }

    var removedMembers: Set<UserIdentity> = []
    if baseKey.memberDirectory, let overrides, !overrides.isEmpty {
      for (id, member) in overrides where !member {
        removedMembers.insert(id)
      }
    }
    var projectedAdded: [UserRowModel] = []
    if baseKey.memberDirectory, !addedMembers.isEmpty, let overrides {
      var seenAdded: Set<UserIdentity> = []
      for user in addedMembers
      where overrides[user.id] == true && !removedMembers.contains(user.id)
        && seenAdded.insert(user.id).inserted
      {
        projectedAdded.append(user)
      }
    }
    let visibleKey = VisibleKey(
      base: baseKey, localSearch: localSearch, removedMembers: removedMembers,
      addedMembers: projectedAdded)
    let visible: [UserRowModel]
    if let cached = visibleMemo, cached.key == visibleKey {
      visible = cached.visible
    } else if projectedAdded.isEmpty, removedMembers.isEmpty, localSearch.isEmpty {
      visible = baseUsers
      visibleMemo = (visibleKey, visible)
    } else {
      let baseIDs = knownMembers?.members ?? []
      var filtered: [UserRowModel] = []
      filtered.reserveCapacity(
        localSearch.isEmpty
          ? baseUsers.count + projectedAdded.count
          : min(baseUsers.count + projectedAdded.count, 32))
      for user in projectedAdded {
        if baseIDs.contains(user.id) { continue }
        if !localSearch.isEmpty, !matches(user, localSearch) { continue }
        filtered.append(user)
      }
      for user in baseUsers {
        if !removedMembers.isEmpty, removedMembers.contains(user.id) { continue }
        if !localSearch.isEmpty, !matches(user, localSearch) { continue }
        filtered.append(user)
      }
      visible = filtered
      visibleMemo = (visibleKey, visible)
    }
    return Result(visible: visible, knownMembers: knownMembers)
  }

  /// Collects visible owned lists in one pass for `ListMembershipSheet`, excluding confirmed
  /// deletions and merging updated summaries for the matching account session.
  static func visibleLists(
    rows: [TimelineEntryRow],
    owner: AccountRef,
    managerOwner: AccountRef?,
    deleted: Set<String>,
    summaries: [String: ListSummary]
  ) -> [ListSummary] {
    let applyManagerState = managerOwner == owner
    var result: [ListSummary] = []
    result.reserveCapacity(rows.count)
    for row in rows {
      for child in row.children {
        guard case .list(let list) = child.content else { continue }
        if applyManagerState, deleted.contains(list.id) { continue }
        if applyManagerState, let updated = summaries[list.id] {
          result.append(updated.keepingMembership(of: list))
        } else {
          result.append(list)
        }
      }
    }
    return result
  }
}
