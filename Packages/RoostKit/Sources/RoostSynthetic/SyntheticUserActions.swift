#if DEBUG
  public import RoostApplication
  import Foundation
  import RoostContracts
  public import RoostDomain
  public import RoostIdentity
  import RoostNetworking
  import RoostPlatform
  public nonisolated struct SyntheticUserActions: UserActionPerforming {
    private let writes: SyntheticWrites
    private let reader: TimelineReader
    public init(writes: SyntheticWrites, reader: TimelineReader) {
      self.writes = writes
      self.reader = reader
    }
    public func change(_ action: UserAction, user: UserIdentity, owner: AccountRef) async throws
      -> UserActionResult
    {
      guard user.userID != owner.id.userID else { throw UserActionError.unavailable }
      try await Task.sleep(for: .milliseconds(300))
      writes.changeUser(action, user: user, account: owner.id)
      return try await refresh(user: user, owner: owner)
    }
    public func refresh(user: UserIdentity, owner: AccountRef) async throws -> UserActionResult {
      try await reader.relationship(user: user, owner: owner)
    }
  }
#endif
