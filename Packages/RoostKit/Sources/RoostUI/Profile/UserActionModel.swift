import Foundation
public import Observation
public import RoostDomain
import RoostIdentity

/// One operation per profile; uncertain writes require a read before another write is offered.
@MainActor @Observable
public final class UserActionModel {
  private let performer: (any UserActionPerforming)?
  private(set) var pending: Set<FollowTarget> = []
  private(set) var uncertain: Set<FollowTarget> = []
  private(set) var unsaved: Set<FollowTarget> = []
  /// A block or unblock still waits or is unknown; only this holds back following. A mute
  /// never does.
  private(set) var blocking: Set<FollowTarget> = []
  /// A successful read also covers a rebuilt header that still has an older partial row.
  private var resolved: Set<FollowTarget> = []
  private let changed: @MainActor (FollowTarget) -> Void
  public init(
    performer: (any UserActionPerforming)?,
    changed: @escaping @MainActor (FollowTarget) -> Void = { _ in }
  ) {
    self.performer = performer
    self.changed = changed
  }
  public var available: Bool { performer != nil }

  func change(_ action: UserAction, user: UserRowModel, owner: AccountRef) {
    let target = FollowTarget(owner: owner, user: user.id)
    let confirmed = action.field == .muted ? user.muted : user.blocked
    guard let performer, user.id.userID != owner.id.userID, !pending.contains(target),
      !uncertain.contains(target), confirmed == !action.desired
    else { return }
    pending.insert(target)
    let blocks = action == .block || action == .unblock
    if blocks { blocking.insert(target) }
    Task {
      do {
        let result = try await performer.change(action, user: user.id, owner: owner)
        remember(result, target: target)
        if blocks { blocking.remove(target) }
        if action == .block || action == .unblock { changed(target) }
        if result.cacheSaved { unsaved.remove(target) } else { unsaved.insert(target) }
      } catch {
        resolved.remove(target)
        uncertain.insert(target)
      }
      pending.remove(target)
    }
  }

  func needsRefresh(user: UserRowModel, owner: AccountRef) -> Bool {
    let target = FollowTarget(owner: owner, user: user.id)
    return user.id.userID != owner.id.userID
      && (uncertain.contains(target)
        || (!resolved.contains(target)
          && (user.followed == nil || user.muted == nil || user.blocked == nil)))
  }

  func refreshIfNeeded(user: UserRowModel, owner: AccountRef) {
    guard !Task.isCancelled else { return }
    guard needsRefresh(user: user, owner: owner) else {
      if user.followed != nil && user.muted != nil && user.blocked != nil {
        resolved.insert(FollowTarget(owner: owner, user: user.id))
      }
      return
    }
    refresh(user: user, owner: owner)
  }

  func refresh(user: UserRowModel, owner: AccountRef) {
    let target = FollowTarget(owner: owner, user: user.id)
    guard let performer, user.id.userID != owner.id.userID, !pending.contains(target) else {
      return
    }
    pending.insert(target)
    Task {
      do {
        let result = try await performer.refresh(user: user.id, owner: owner)
        guard result.relationship.account == owner.id, result.relationship.user == user.id else {
          throw UserActionError.unconfirmed
        }
        remember(result, target: target)
        // Missing fields are not permission to issue a guessed toggle.
        if result.relationship.fields[.muted] != nil && result.relationship.fields[.blocked] != nil
        {
          uncertain.remove(target)
          blocking.remove(target)
        } else {
          uncertain.insert(target)
        }
        if result.cacheSaved { unsaved.remove(target) } else { unsaved.insert(target) }
      } catch {
        resolved.remove(target)
        uncertain.insert(target)
      }
      pending.remove(target)
    }
  }

  private func remember(_ result: UserActionResult, target: FollowTarget) {
    let value = result.relationship
    if value.account == target.owner.id, value.user == target.user,
      value.fields[.following] != nil, value.fields[.muted] != nil, value.fields[.blocked] != nil
    {
      resolved.insert(target)
    } else {
      resolved.remove(target)
    }
  }
}
