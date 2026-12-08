#if DEBUG
  import RoostLive
  import Foundation
  import RoostContracts
  public import RoostDomain
  public import RoostIdentity
  import RoostNetworking
  import RoostPlatform
  /// Local UI-test pinning, without contacting X: changes are confirmed after a short pause and
  /// the synthetic pinned set reads them back.
  public nonisolated struct SyntheticPinning: PinnedTimelinesChanging {
    private let writes: SyntheticWrites
    public init(writes: SyntheticWrites) { self.writes = writes }
    public func pin(_ target: PinnedTimelineTarget, owner: AccountRef) async throws {
      try await Task.sleep(for: .milliseconds(300))
      writes.pin(target, account: owner.id)
    }
    public func setPinned(_ targets: [PinnedTimelineTarget], owner: AccountRef) async throws {
      try await Task.sleep(for: .milliseconds(300))
      writes.setPinned(targets, account: owner.id)
    }
  }
#endif
