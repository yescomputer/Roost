#if DEBUG
  import RoostLive
  import Foundation
  import RoostContracts
  public import RoostDomain
  public import RoostIdentity
  import RoostNetworking
  import RoostPlatform
  /// Local UI-test list follows, without contacting X: confirmed after a short pause and read
  /// back by the synthetic pages; unfollowing unpins the list, as X does.
  public nonisolated struct SyntheticListFollowing: ListFollowChanging {
    private let writes: SyntheticWrites
    public init(writes: SyntheticWrites) { self.writes = writes }
    public func setFollowing(_ desired: Bool, list: String, owner: AccountRef) async throws {
      try await Task.sleep(for: .milliseconds(300))
      writes.followList(desired, list: list, account: owner.id)
    }
  }
#endif
