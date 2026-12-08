public import RoostIdentity

/// A confirmed cancellation retires repost event IDs, never the original post identity.
public struct ConfirmedRepostRemoval: Sendable {
  public let original: PostIdentity
  public var outerPosts: Set<PostIdentity>
  public let repostCount: Int?
  public var version: PostProjectionVersion? = nil

  public init(original: PostIdentity, outerPosts: Set<PostIdentity>, repostCount: Int?) {
    self.original = original
    self.outerPosts = outerPosts
    self.repostCount = repostCount
  }

  public func matchingOuterPost(_ item: TimelineItemContent, account: AccountID) -> PostIdentity? {
    guard case .post(_, let repost?) = item,
      repost.original.identity == original, repost.outerPost != original,
      repost.actor == UserIdentity(provider: account.provider, userID: account.userID)
    else { return nil }
    return repost.outerPost
  }
}

/// Updates saved pages only after the server has confirmed cancellation. Disk failure does
/// not turn a successful remote write into a retryable remote failure.
public protocol RepostRemovalSaving: Sendable {
  func saveRepostRemoval(_ removal: ConfirmedRepostRemoval, owner: AccountRef) async throws
    -> Set<PostIdentity>
}
