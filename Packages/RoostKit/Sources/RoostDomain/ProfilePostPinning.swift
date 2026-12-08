public struct ProfilePostPinSnapshot: Sendable, Equatable {
  public let target: PostManagementTarget
  public let pin: ProfilePostPin
  public init(target: PostManagementTarget, pin: ProfilePostPin) {
    self.target = target
    self.pin = pin
  }
}

public protocol ProfilePostPinManaging: Sendable {
  func refresh(_ target: PostManagementTarget) async throws -> ProfilePostPinSnapshot
  /// Expected state is what the confirmation described; X's acknowledgement confirms the
  /// requested pin without reading the profile again.
  func change(_ pinning: Bool, from expected: ProfilePostPinSnapshot) async throws
    -> ProfilePostPinSnapshot
}
