public import RoostIdentity

public enum PostDeletionError: Error, Sendable, Equatable { case notOwned, inProgress }

/// Only confirmed remote deletions reach saved pages. A cache failure does not make the
/// successful server deletion retryable.
public protocol PostDeletionSaving: Sendable {
  func savePostDeletion(_ post: PostIdentity, owner: AccountRef) async throws
}

public actor PostDeletionCoordinator {
  private struct Target: Hashable {
    let post: PostIdentity
    let owner: AccountRef
  }
  private let store: TimelineStore
  private let performer: any PostDeleting
  private let persistence: any PostDeletionSaving
  private var pending: Set<Target> = []

  public init(
    store: TimelineStore, performer: any PostDeleting, persistence: any PostDeletionSaving
  ) {
    self.store = store
    self.performer = performer
    self.persistence = persistence
  }

  /// Returning means the server confirmed deletion. False reports only offline-copy failure;
  /// another call can retry that save but never repeats the confirmed remote deletion.
  public func delete(_ post: PostIdentity, owner: AccountRef) async throws -> Bool {
    let target = Target(post: post, owner: owner)
    guard pending.insert(target).inserted else { throw PostDeletionError.inProgress }
    defer { pending.remove(target) }
    let confirmed = try await store.validatePostDeletion(post, account: owner)
    if !confirmed {
      try await performer.delete(post, owner: owner)
      try await store.applyPostDeletion(post, account: owner)
    }
    do {
      try await persistence.savePostDeletion(post, owner: owner)
      _ = try await store.validatePostDeletion(post, account: owner)
      return true
    } catch {
      _ = try await store.validatePostDeletion(post, account: owner)
      return false
    }
  }
}
