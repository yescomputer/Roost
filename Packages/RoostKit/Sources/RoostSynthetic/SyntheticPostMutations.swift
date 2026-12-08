#if DEBUG
  import RoostLive
  import Foundation
  import RoostContracts
  public import RoostDomain
  public import RoostIdentity
  import RoostNetworking
  import RoostPlatform
  /// Local UI-test writes, without contacting X: changes are confirmed after a short pause, as
  /// X would, except on the third synthetic post, where X is made to refuse them. A launch mode
  /// can make X slow to answer (`post-write-slow`), or lose the answer to a sent write, either
  /// before applying it (`post-write-unknown`) or after (`post-write-unknown-applied`).
  public nonisolated struct SyntheticPostMutations: PostMutationPerforming {
    public static let refusedPost = PostIdentity(postID: "800003")
    private let writes: SyntheticWrites
    private let mode: String
    /// Confirmed changes are kept in `writes`, which the synthetic pages read back.
    public init(writes: SyntheticWrites, mode: String = "success") {
      self.writes = writes
      self.mode = mode
    }
    public func perform(
      _ action: PostAction, desired: Bool, post: PostIdentity, owner: AccountRef
    ) async throws -> MutationOutcome {
      switch mode {
      case "post-write-slow": try await Task.sleep(for: .seconds(6))
      case "post-write-unknown", "post-write-unknown-applied":
        try await Task.sleep(for: .seconds(2))
      default: try await Task.sleep(for: .milliseconds(300))
      }
      guard post != Self.refusedPost else { throw PostMutationError.rejected }
      if mode == "post-write-unknown" { throw MutationOutcomeUnknown() }
      writes.record(action, desired, post: post, account: owner.id)
      if mode == "post-write-unknown-applied" { throw MutationOutcomeUnknown() }
      return .applied
    }
  }
#endif
