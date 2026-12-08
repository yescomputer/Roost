public import RoostIdentity

public enum ProfilePostPin: Sendable, Equatable, Codable {
  case none
  case post(PostIdentity)
}
