public import RoostIdentity

public enum HiddenReplyState: Sendable, Equatable { case visible, hidden, unknown }

public struct HiddenRepliesSnapshot: Sendable, Equatable {
  public let replies: Set<PostIdentity>
  public let explicitlyEmpty: Bool

  public init(replies: Set<PostIdentity>, explicitlyEmpty: Bool) {
    self.replies = replies
    self.explicitlyEmpty = explicitlyEmpty
  }

  public func state(of reply: PostIdentity) -> HiddenReplyState {
    replies.contains(reply) ? .hidden : explicitlyEmpty ? .visible : .unknown
  }
}
