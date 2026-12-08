public import RoostDomain
public import RoostIdentity

extension HiddenRepliesSnapshot {
  /// Only the observed first screen is read. A target returned directly proves membership;
  /// an explicit empty AddEntries proves this bounded empty state. A target missing from a
  /// nonempty first screen stays unknown, regardless of local pagination policy. Cursors,
  /// tombstones, unavailable posts and other instructions carry no reply and are skipped.
  public static func decode(_ data: JSONValue, root: PostIdentity) throws -> Self {
    let result = data.at(["tweet", "result"])
    if let id = result?.at(["rest_id"]), id != .string(root.postID) {
      throw ThreadDetailError.unconfirmed
    }
    guard
      let instructions = result?.at(["timeline_response", "timeline", "instructions"])?.arrayValue,
      !instructions.isEmpty
    else { throw ThreadDetailError.unconfirmed }
    var ids: Set<PostIdentity> = []
    var empty = true
    var add = false
    for instruction in instructions where instruction.at(["type"]) == .string("TimelineAddEntries")
    {
      guard let entries = instruction.at(["entries"])?.arrayValue else {
        throw ThreadDetailError.unconfirmed
      }
      add = true
      if !entries.isEmpty { empty = false }
      for entry in entries {
        guard let content = entry.at(["content"]),
          content.at(["__typename"]) == .string("TimelineTimelineItem"),
          var tweet = content.at(["itemContent", "tweet_results", "result"])
        else { continue }
        if tweet.at(["__typename"]) == .string("TweetWithVisibilityResults"),
          let inner = tweet.at(["tweet"])
        {
          tweet = inner
        }
        guard tweet.at(["__typename"]) == .string("Tweet") || tweet.at(["__typename"]) == nil,
          tweet.at(["rest_id"]) != nil
        else { continue }
        guard let id = tweet.at(["rest_id"])?.stringValue, !id.isEmpty, id != root.postID,
          tweet.at(["legacy", "id_str"]) == .string(id),
          tweet.at(["legacy", "conversation_id_str"]) == .string(root.postID),
          let author = tweet.at(["legacy", "user_id_str"])?.stringValue, !author.isEmpty,
          tweet.at(["core", "user_results", "result", "rest_id"]) == .string(author),
          tweet.at(["legacy", "in_reply_to_status_id_str"])?.stringValue?.isEmpty == false
        else { throw ThreadDetailError.unconfirmed }
        ids.insert(PostIdentity(postID: id))
      }
    }
    guard add else { throw ThreadDetailError.unconfirmed }
    return Self(replies: ids, explicitlyEmpty: empty)
  }
}
