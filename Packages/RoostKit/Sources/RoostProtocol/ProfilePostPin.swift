public import RoostDomain
public import RoostIdentity

extension ProfilePostPin {
  /// The observed profile spells an empty pin as pinned_items:{} and one pin as
  /// pinned_items.tweet_ids_str:[id]. Other keys beside it are ignored; a missing object or an
  /// unreadable pin list remains unknown.
  public static func decode(_ data: JSONValue, owner: UserIdentity) throws -> Self {
    guard let user = data.at(["user", "result"]), user.at(["__typename"]) == .string("User"),
      user.at(["rest_id"]) == .string(owner.userID),
      let items = user.at(["pinned_items"])?.objectValue
    else { throw ThreadDetailError.unconfirmed }
    guard let value = items["tweet_ids_str"] else { return .none }
    guard let ids = value.arrayValue, ids.count <= 1 else { throw ThreadDetailError.unconfirmed }
    guard let first = ids.first else { return .none }
    guard let id = first.stringValue, !id.isEmpty, id.utf8.count <= 256 else {
      throw ThreadDetailError.unconfirmed
    }
    return .post(PostIdentity(postID: id))
  }

  /// A Premium account's pin also adds the post to Highlights, so `added_tweet_to_highlights`
  /// may be true, false or absent.
  public static func acknowledgement(_ data: JSONValue, pinning: Bool) throws {
    let value = data.at([pinning ? "pin_tweet" : "unpin_tweet"])
    let highlights = value?.at(["added_tweet_to_highlights"])
    guard value?.objectValue != nil, let message = value?.at(["message"])?.stringValue,
      !message.isEmpty, message.utf8.count <= 4096,
      highlights == nil || highlights?.boolValue != nil
    else { throw ThreadDetailError.unconfirmed }
  }
}
