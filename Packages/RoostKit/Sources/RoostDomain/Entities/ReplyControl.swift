/// Who may reply to a post, as the official web client's five choices.
public enum ReplyControl: Sendable, Equatable, Codable {
  case everyone
  /// Accounts you follow (`Community` on the wire).
  case accountsYouFollow
  /// Accounts you follow and who they follow (`MyNetwork`).
  case network
  /// Only accounts you mention (`ByInvitation`).
  case mentionedOnly
  case verified
  case unsupported(String)
  case unavailable

  /// The wire mode sent at creation and to ConversationControlChange. Everyone is the absence
  /// of `conversation_control` at creation and ConversationControlDelete afterwards.
  public var wireMode: String? {
    switch self {
    case .everyone: nil
    case .accountsYouFollow: "Community"
    case .network: "MyNetwork"
    case .mentionedOnly: "ByInvitation"
    case .verified: "Verified"
    case .unsupported(let raw): raw
    case .unavailable: nil
    }
  }
}
