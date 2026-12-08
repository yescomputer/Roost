public import RoostIdentity

/// A user already present in this account's local timeline cache. This is not a remote search
/// result and does not claim a current relationship or username beyond the saved snapshot.
public struct MentionCandidate: Sendable, Equatable, Identifiable {
  public let id: UserIdentity
  public let name: String
  public let username: String
  public init?(id: UserIdentity, name: String?, username: String) {
    guard !id.userID.isEmpty, (1...15).contains(username.utf8.count),
      username.utf8.allSatisfy({
        (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 95
      })
    else { return nil }
    self.id = id
    self.name = name.flatMap { $0.isEmpty ? nil : $0 } ?? username
    self.username = username
  }
}
