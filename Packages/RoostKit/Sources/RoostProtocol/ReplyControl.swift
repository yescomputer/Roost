public import RoostDomain
public import RoostIdentity

extension ReplyControl {
  /// In the observed complete Tweet detail, Delete removes this object and the official
  /// selection becomes Everyone. Null, a malformed object and an unknown mode do not.
  public static func decode(
    _ tweet: JSONValue, allowingVisibilityWrapper: Bool = false
  ) -> Self {
    guard allowingVisibilityWrapper || tweet.at(["__typename"]) == .string("Tweet"),
      tweet.at(["rest_id"])?.stringValue?.isEmpty == false,
      tweet.at(["legacy"])?.objectValue != nil
    else { return .unavailable }
    guard let value = tweet.at(["conversation_control_details"]) else { return .everyone }
    guard value.objectValue != nil, let mode = value.at(["mode"])?.stringValue,
      !mode.isEmpty, mode.utf8.count <= 128
    else { return .unavailable }
    switch mode {
    case "Community": return .accountsYouFollow
    case "MyNetwork": return .network
    case "ByInvitation": return .mentionedOnly
    case "Verified": return .verified
    default: return .unsupported(mode)
    }
  }
}

/// A capability read, not a selected policy. The official composer offers all five choices
/// while `get_conversation_control_settings` listed one available policy, and one of those
/// choices (`MyNetwork`) was still refused when written. A successful read therefore permits
/// the feature and its choices; only a fresh detail confirms a post's audience.
public enum ReplyControlCapability {
  public static func canChange(_ data: JSONValue) throws -> Bool {
    guard let values = data.at(["get_conversation_control_settings", "settings"])?.arrayValue,
      values.count <= 128
    else { throw ThreadDetailError.unconfirmed }
    var any = false
    var seen: Set<String> = []
    for value in values {
      guard let policy = value.at(["policy"])?.stringValue,
        let available = value.at(["available"])?.boolValue
      else { throw ThreadDetailError.unconfirmed }
      guard seen.insert(policy).inserted else { throw ThreadDetailError.unconfirmed }
      any = any || available
    }
    return any
  }

  /// Kept for the earlier two-choice record: it only answers whether any setting is usable.
  public static func supportsFollowing(_ data: JSONValue) throws -> Bool {
    try canChange(data)
  }
}
