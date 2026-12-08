/// A selected community belongs to the draft's account. Its opaque ID is the destination;
/// the saved name is presentation only and never resolves or replaces that identity.
public struct CommunityDraftTarget: Sendable, Equatable, Codable {
  public let id: String
  public let name: String
  /// The observed ordinary community form also shares with followers. The unobserved
  /// broadcast=false variant cannot silently replace that audience when reopening a draft.
  public let broadcast: Bool

  public init(id: String, name: String, broadcast: Bool) {
    self.id = id
    self.name = name
    self.broadcast = broadcast
  }

  public var isValid: Bool {
    !id.isEmpty && id.utf8.count <= 1024 && !name.isEmpty && name.utf8.count <= 4096 && broadcast
  }
}
