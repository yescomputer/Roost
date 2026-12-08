#if DEBUG
  import Foundation
  import RoostContracts
  public import RoostDomain
  public import RoostIdentity
  import RoostNetworking
  import RoostPlatform
  /// Local UI-test follows, without contacting X: confirmed after a short pause and read back
  /// by the synthetic pages.
  public nonisolated struct SyntheticFollowing: FollowPerforming {
    private let writes: SyntheticWrites
    public init(writes: SyntheticWrites) { self.writes = writes }
    public func setFollowing(_ desired: Bool, user: UserIdentity, owner: AccountRef)
      async throws -> MutationOutcome
    {
      try await Task.sleep(for: .milliseconds(300))
      writes.follow(desired, user: user, account: owner.id)
      return .applied
    }
  }
#endif
