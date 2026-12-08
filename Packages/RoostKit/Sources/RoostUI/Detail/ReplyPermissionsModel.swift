import Foundation
public import Observation
public import RoostApplication
public import RoostDomain
public import RoostIdentity

/// Shared by menus in every page of one account session. A definite failure keeps the last
/// confirmed state and may be tried again; an unknown result requires a new read. Switching
/// accounts makes all late UI results ineligible.
@MainActor @Observable
public final class ReplyPermissionsModel {
  private let manager: (any ReplyPermissionManaging)?
  private let reader: TimelineReader?
  private let updates: PostManagementUpdates?
  let owner: AccountRef?
  private var isInvalidated = false
  private var generation = UUID()
  private(set) var values: [PostIdentity: ReplyPermissionSnapshot] = [:]
  private(set) var pending: Set<PostIdentity> = []
  /// Writes under way; a read alone never holds the sheet open.
  private(set) var saving: Set<PostIdentity> = []
  /// The failure category per post; a refusal keeps its code and an unknown result is not a
  /// success or a plain failure.
  private(set) var failures: [PostIdentity: PostManagementFailure] = [:]
  public var failed: Set<PostIdentity> { Set(failures.keys) }
  private(set) var cacheFailed: Set<PostIdentity> = []
  public init(
    manager: (any ReplyPermissionManaging)?, reader: TimelineReader? = nil,
    updates: PostManagementUpdates? = nil, owner: AccountRef? = nil
  ) {
    self.manager = manager
    self.reader = reader
    self.updates = updates
    self.owner = owner
  }
  public var available: Bool { manager != nil }

  package func invalidate() {
    guard !isInvalidated else { return }
    isInvalidated = true
    generation = UUID()
    values = [:]
    pending = []
    saving = []
    failures = [:]
    cacheFailed = []
  }

  func refresh(_ target: PostManagementTarget) async {
    guard let manager, !isInvalidated, owner == target.owner, !pending.contains(target.post) else {
      return
    }
    let token = generation
    pending.insert(target.post)
    // The last confirmed state stays visible while the latest one is read.
    do {
      let result = try await manager.refresh(target)
      guard !isInvalidated, owner == target.owner, generation == token else { return }
      guard result.target == target else { throw PostManagementError.unconfirmed }
      values[target.post] = result
      failures.removeValue(forKey: target.post)
    } catch {
      guard !isInvalidated, owner == target.owner, generation == token else { return }
      failures[target.post] = Self.failure(error)
    }
    pending.remove(target.post)
  }

  func change(_ desired: ReplyPermission, target: PostManagementTarget) async -> Bool {
    guard let manager, !isInvalidated, owner == target.owner, !pending.contains(target.post),
      failures[target.post] != .unknown, let before = values[target.post],
      before.target == target, before.canChange,
      before.control != .unavailable
    else { return false }
    let token = generation
    pending.insert(target.post)
    saving.insert(target.post)
    defer { saving.remove(target.post) }
    do {
      let result = try await manager.change(desired, target: target)
      guard !isInvalidated, owner == target.owner, generation == token else { return false }
      guard result.target == target, result.control == desired.control else {
        throw PostManagementError.unconfirmed
      }
      values[target.post] = result
      failures.removeValue(forKey: target.post)
      var saved = true
      do {
        try await reader?.invalidatePostManagement(
          target.post, owner: target.owner,
          profileChanged: false)
      } catch { saved = false }
      guard !isInvalidated, owner == target.owner, generation == token else { return false }
      if saved { cacheFailed.remove(target.post) } else { cacheFailed.insert(target.post) }
      updates?.confirm(target.post, owner: target.owner, profileChanged: false)
      pending.remove(target.post)
      return true
    } catch {
      guard !isInvalidated, owner == target.owner, generation == token else { return false }
      failures[target.post] = Self.failure(error)
      pending.remove(target.post)
      return false
    }
  }

  public func failure(for post: PostIdentity) -> PostManagementFailure? {
    failures[post]
  }

  static func failure(_ error: any Error) -> PostManagementFailure {
    (error as? PostManagementError)?.failure ?? .unknown
  }
}
