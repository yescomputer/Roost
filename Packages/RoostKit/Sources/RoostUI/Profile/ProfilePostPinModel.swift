import Foundation
public import Observation
public import RoostApplication
public import RoostDomain
public import RoostIdentity

@MainActor @Observable public final class ProfilePostPinModel {
  private let manager: (any ProfilePostPinManaging)?
  private let reader: TimelineReader?
  private let updates: PostManagementUpdates?
  let owner: AccountRef?
  private var isInvalidated = false
  private var generation = UUID()
  private(set) var values: [PostIdentity: ProfilePostPinSnapshot] = [:]
  private(set) var pending: Set<PostIdentity> = []
  /// Writes under way; a read alone never holds the sheet open.
  private(set) var saving: Set<PostIdentity> = []
  private(set) var failed: Set<PostIdentity> = []
  private(set) var cacheFailed: Set<PostIdentity> = []
  public init(
    manager: (any ProfilePostPinManaging)?, reader: TimelineReader? = nil,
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
    failed = []
    cacheFailed = []
  }
  func refresh(_ target: PostManagementTarget) async {
    guard let manager, !isInvalidated, owner == target.owner, pending.isEmpty else { return }
    let token = generation
    pending.insert(target.post)
    do {
      let result = try await manager.refresh(target)
      guard !isInvalidated, owner == target.owner, generation == token else { return }
      guard result.target == target else { throw PostManagementError.unconfirmed }
      accept(result)
      failed.remove(target.post)
    } catch {
      guard !isInvalidated, owner == target.owner, generation == token else { return }
      failed.insert(target.post)
    }
    pending.remove(target.post)
  }
  func change(_ pinning: Bool, target: PostManagementTarget) async -> Bool {
    guard let manager, !isInvalidated, owner == target.owner, pending.isEmpty,
      let before = values[target.post], before.target == target
    else { return false }
    let token = generation
    pending.insert(target.post)
    saving.insert(target.post)
    defer { saving.remove(target.post) }
    do {
      let result = try await manager.change(pinning, from: before)
      guard !isInvalidated, owner == target.owner, generation == token else { return false }
      guard result.target == target,
        result.pin == (pinning ? .post(target.post) : .none)
      else { throw PostManagementError.unconfirmed }
      accept(result)
      failed.remove(target.post)
      var saved = true
      do {
        try await reader?.invalidatePostManagement(
          target.post, owner: target.owner,
          profileChanged: true)
      } catch { saved = false }
      guard !isInvalidated, owner == target.owner, generation == token else { return false }
      if saved { cacheFailed.remove(target.post) } else { cacheFailed.insert(target.post) }
      updates?.confirm(target.post, owner: target.owner, profileChanged: true)
      pending.remove(target.post)
      return true
    } catch {
      guard !isInvalidated, owner == target.owner, generation == token else { return false }
      failed.insert(target.post)
      pending.remove(target.post)
      return false
    }
  }
  private func accept(_ value: ProfilePostPinSnapshot) {
    // A profile has one pin. One confirmed read updates every previously checked post.
    for key in values.keys {
      if let old = values[key] {
        values[key] = ProfilePostPinSnapshot(target: old.target, pin: value.pin)
      }
    }
    values[value.target.post] = value
  }
}
