public import Foundation
public import RoostIdentity

/// Captured before a list request. Each bucket must still have the captured revision to prune it.
public struct MutedKeywordHistorySnapshot: Sendable {
  package let owner: AccountRef
  package let scope: String
  package let fence: DispatchFence
  package let revisions: [UInt64: UUID]
  package init(
    owner: AccountRef, scope: String, fence: DispatchFence, revisions: [UInt64: UUID]
  ) {
    self.owner = owner
    self.scope = scope
    self.fence = fence
    self.revisions = revisions
  }
}
