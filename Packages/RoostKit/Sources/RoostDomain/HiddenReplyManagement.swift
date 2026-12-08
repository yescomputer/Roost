public import RoostIdentity

public struct HiddenReplyTarget: Sendable, Hashable, Identifiable {
  public var id: Self { self }
  public let owner: AccountRef
  public let root: PostIdentity
  public let reply: PostIdentity
  public init(owner: AccountRef, root: PostIdentity, reply: PostIdentity) {
    self.owner = owner
    self.root = root
    self.reply = reply
  }
}
public struct HiddenReplySnapshot: Sendable, Equatable {
  public let target: HiddenReplyTarget
  public let state: HiddenReplyState
  public init(target: HiddenReplyTarget, state: HiddenReplyState) {
    self.target = target
    self.state = state
  }
}
public protocol HiddenReplyManaging: Sendable {
  func refresh(_ target: HiddenReplyTarget) async throws -> HiddenReplySnapshot
  func change(_ hidden: Bool, from expected: HiddenReplySnapshot) async throws
    -> HiddenReplySnapshot
}
