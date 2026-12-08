import Foundation
public import Observation
public import RoostApplication
public import RoostDomain
public import RoostIdentity

@MainActor @Observable public final class HiddenReplyModel {
  private let manager: (any HiddenReplyManaging)?
  private let reader: TimelineReader?
  private let updates: PostManagementUpdates?
  let owner: AccountRef?
  private var isInvalidated = false
  private var generation = UUID()
  private(set) var values: [HiddenReplyTarget: HiddenReplySnapshot] = [:]
  private(set) var pending: Set<HiddenReplyTarget> = []
  /// Writes under way; a read alone never holds the sheet open.
  private(set) var saving: Set<HiddenReplyTarget> = []
  private(set) var failed: Set<HiddenReplyTarget> = []
  private(set) var cacheFailed: Set<HiddenReplyTarget> = []
  public init(
    manager: (any HiddenReplyManaging)?, reader: TimelineReader? = nil,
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
  func refresh(_ target: HiddenReplyTarget) async {
    guard let manager, !isInvalidated, owner == target.owner, !pending.contains(target) else {
      return
    }
    let token = generation
    pending.insert(target)
    // The last confirmed state stays visible while the latest one is read.
    do {
      let value = try await manager.refresh(target)
      guard !isInvalidated, owner == target.owner, generation == token else { return }
      guard value.target == target else { throw PostManagementError.unconfirmed }
      values[target] = value
      failed.remove(target)
    } catch {
      guard !isInvalidated, owner == target.owner, generation == token else { return }
      failed.insert(target)
    }
    pending.remove(target)
  }
  func change(_ hidden: Bool, target: HiddenReplyTarget) async -> Bool {
    guard let manager, !isInvalidated, owner == target.owner, !pending.contains(target),
      let before = values[target]
    else { return false }
    let token = generation
    pending.insert(target)
    saving.insert(target)
    defer { saving.remove(target) }
    do {
      let value = try await manager.change(hidden, from: before)
      guard !isInvalidated, owner == target.owner, generation == token else { return false }
      guard value.target == target, value.state == (hidden ? .hidden : .visible) else {
        throw PostManagementError.unconfirmed
      }
      values[target] = value
      failed.remove(target)
      var saved = true
      do {
        try await reader?.invalidatePostManagement(
          target.root, owner: target.owner, profileChanged: false)
        try await reader?.invalidatePostManagement(
          target.reply, owner: target.owner, profileChanged: false)
      } catch { saved = false }
      guard !isInvalidated, owner == target.owner, generation == token else { return false }
      if saved { cacheFailed.remove(target) } else { cacheFailed.insert(target) }
      updates?.confirm(target.root, owner: target.owner, profileChanged: false)
      updates?.confirm(target.reply, owner: target.owner, profileChanged: false)
      pending.remove(target)
      return true
    } catch {
      guard !isInvalidated, owner == target.owner, generation == token else { return false }
      failed.insert(target)
      pending.remove(target)
      return false
    }
  }
}
