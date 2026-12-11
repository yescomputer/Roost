import Foundation
public import Observation
package import RoostDomain
public import RoostIdentity
import RoostPlatform
import SwiftUI

/// Confirmed deletion and local history belong to the post-action feature.
@MainActor @Observable public final class PostDeletionModel {
  public private(set) var cacheWriteFailures: Set<AccountRef> = []
  /// Observed as a whole; views read one post through `isPending(_:)`, so deleting one post
  /// invalidates only rows for that post.
  @ObservationIgnored private var storedPending: Set<PostManagementTarget> = []
  private(set) var pending: Set<PostManagementTarget> {
    get {
      access(keyPath: \.pending)
      return storedPending
    }
    set {
      let old = storedPending
      withMutation(keyPath: \.pending) { storedPending = newValue }
      pendingSlots.publish(from: old, to: newValue)
    }
  }
  @ObservationIgnored private let pendingSlots = KeyedObservation<PostManagementTarget, Bool>()
  let owner: AccountRef?
  @ObservationIgnored private var isInvalidated = false
  @ObservationIgnored private var generation = UUID()
  @ObservationIgnored private let coordinator: PostDeletionCoordinator
  @ObservationIgnored private let history: any ReadingHistoryStoring
  @ObservationIgnored private let updates: PostManagementUpdates

  package init(
    coordinator: PostDeletionCoordinator, history: any ReadingHistoryStoring,
    updates: PostManagementUpdates, owner: AccountRef? = nil
  ) {
    self.coordinator = coordinator
    self.history = history
    self.updates = updates
    self.owner = owner
  }

  package func invalidate() {
    guard !isInvalidated else { return }
    isInvalidated = true
    generation = UUID()
    guard !storedPending.isEmpty else { return }
    let old = storedPending
    withMutation(keyPath: \.pending) { storedPending.removeAll() }
    pendingSlots.publish(from: old, to: [])
  }
  func isPending(_ post: PostRowModel) -> Bool {
    guard !isInvalidated, let id = post.id else { return false }
    let target = PostManagementTarget(owner: post.owner, post: id)
    return pendingSlots.contains(target, current: storedPending.contains(target))
  }
  public func delete(_ row: PostRowModel) async throws {
    guard !isInvalidated, let post = row.id, owner == row.owner else {
      throw OwnershipError.superseded
    }
    let owner = row.owner
    let target = PostManagementTarget(owner: owner, post: post)
    guard !storedPending.contains(target) else { throw PostDeletionError.inProgress }
    withMutation(keyPath: \.pending) { _ = storedPending.insert(target) }
    pendingSlots.publish(target, true)
    let generation = self.generation
    defer {
      if self.generation == generation, storedPending.contains(target) {
        withMutation(keyPath: \.pending) { _ = storedPending.remove(target) }
        pendingSlots.publish(target, false)
      }
    }
    let saved = try await coordinator.delete(post, owner: owner)
    guard !isInvalidated, self.owner == owner, self.generation == generation else {
      throw OwnershipError.superseded
    }
    if !saved { cacheWriteFailures.insert(owner) }
    do { try await history.updateStatuses([post: .deleted], owner: owner) } catch {
      guard !isInvalidated, self.owner == owner, self.generation == generation else {
        throw OwnershipError.superseded
      }
      cacheWriteFailures.insert(owner)
    }
    guard !isInvalidated, self.owner == owner, self.generation == generation else {
      throw OwnershipError.superseded
    }
    updates.deleted(post, replyTo: row.replyTo, quote: row.quote?.id, owner: owner)
  }

  package func retain(_ owners: Set<AccountRef>) { cacheWriteFailures.formIntersection(owners) }
  func dismissCacheFailure(for owner: AccountRef) { cacheWriteFailures.remove(owner) }
}

/// The deletion action can be installed without constructing a publication adapter.
package actor DeferredPostDeletion: PostDeleting {
  private let make: @Sendable () -> any PostDeleting
  private var backend: (any PostDeleting)?
  package init(make: @escaping @Sendable () -> any PostDeleting) { self.make = make }
  package func delete(_ post: PostIdentity, owner: AccountRef) async throws {
    try Task.checkCancellation()
    let resolved: any PostDeleting
    if let backend {
      resolved = backend
    } else {
      let created = make()
      backend = created
      resolved = created
    }
    try await resolved.delete(post, owner: owner)
  }
}
