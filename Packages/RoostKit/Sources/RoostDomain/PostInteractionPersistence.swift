public import RoostIdentity

/// A projection captured atomically with the confirmation. Its current interaction facts
/// (including unknown values) update cached occurrences of the same original.
public struct ConfirmedPostInteraction: Sendable {
  public let action: PostAction
  public let projection: PostProjection
  public init(action: PostAction, projection: PostProjection) {
    self.action = action
    self.projection = projection
  }
}

public protocol PostInteractionSaving: Sendable {
  func savePostInteraction(_ confirmation: ConfirmedPostInteraction, owner: AccountRef) async throws
}
