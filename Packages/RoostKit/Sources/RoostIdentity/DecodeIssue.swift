public struct DecodeIssue: Sendable, Equatable, Codable {
  public enum Reason: String, Sendable, Codable {
    case invalidRoot, malformedError, invalidItem, missingIdentity, unknownType, aliasConflict,
      budgetExceeded
  }
  public let path: [String]
  public let reason: Reason
  public init(path: [String], reason: Reason) {
    self.path = path
    self.reason = reason
  }
}
