public import RoostIdentity

/// Missing relationship fields stay unknown. The source is always the viewing account.
public struct ProfileRelationship: Sendable, Equatable {
  public let source: UserIdentity
  public let target: UserIdentity
  public let following: Bool?
  public let wantRetweets: Bool?
  public init(source: UserIdentity, target: UserIdentity, following: Bool?, wantRetweets: Bool?) {
    self.source = source
    self.target = target
    self.following = following
    self.wantRetweets = wantRetweets
  }
}
