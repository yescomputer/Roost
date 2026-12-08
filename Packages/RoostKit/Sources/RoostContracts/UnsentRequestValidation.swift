import Foundation
import RoostIdentity

/// The nine observed saved-post bodies form a closed schema. This runs at the reviewed
/// boundary as well as in the service; an untyped caller cannot smuggle an extra wire field.
enum UnsentRequestValidation {
  static func validate(operation: String?, values: [String: JSONValue])
    throws(ReviewedEndpointError)
  {
    let keys: Set<String>
    switch operation {
    case "FetchDraftTweets", "FetchScheduledTweets":
      guard values.count == 1, values["ascending"]?.boolValue != nil else { throw .disallowedValue }
      return
    case "CreateDraftTweet": keys = ["post_tweet_request"]
    case "EditDraftTweet": keys = ["draft_tweet_id", "post_tweet_request"]
    case "DeleteDraftTweets": keys = ["draft_tweet_ids"]
    case "DeleteDraftTweet": keys = ["draft_tweet_id"]
    case "CreateScheduledTweet": keys = ["execute_at", "post_tweet_request"]
    case "EditScheduledTweet": keys = ["scheduled_tweet_id", "execute_at", "post_tweet_request"]
    case "DeleteScheduledTweet": keys = ["scheduled_tweet_id"]
    default: return
    }
    guard Set(values.keys) == keys else { throw .disallowedValue }
    for key in ["draft_tweet_id", "scheduled_tweet_id"] where keys.contains(key) {
      guard validID(values[key]) else { throw .disallowedValue }
    }
    if let value = values["draft_tweet_ids"] {
      guard let ids = value.arrayValue, !ids.isEmpty, ids.allSatisfy(validID),
        Set(ids.compactMap(\.stringValue)).count == ids.count
      else { throw .disallowedValue }
    }
    if let value = values["execute_at"] {
      guard let seconds = value.integerValue, seconds > 0, seconds <= 253_402_300_799 else {
        throw .disallowedValue
      }
    }
    if let request = values["post_tweet_request"] {
      guard let fields = request.objectValue,
        Set(fields.keys).isSubset(of: [
          "status", "media_ids", "thread_tweets", "auto_populate_reply_metadata",
          "exclude_reply_user_ids", "in_reply_to_status_id", "attachment_url",
          "content_disclosure_options",
        ]),
        fields["status"]?.stringValue != nil, validIDs(fields["media_ids"]),
        fields["auto_populate_reply_metadata"]?.boolValue != nil,
        fields["exclude_reply_user_ids"] == .array([]),
        let parts = fields["thread_tweets"]?.arrayValue,
        parts.allSatisfy({ value in
          guard let part = value.objectValue else { return false }
          return Set(part.keys) == ["status", "media_ids"] && part["status"]?.stringValue != nil
            && validIDs(part["media_ids"])
        })
      else { throw .disallowedValue }
      if let reply = fields["in_reply_to_status_id"], !validID(reply) { throw .disallowedValue }
      if let quote = fields["attachment_url"] {
        guard let text = quote.stringValue, let url = URL(string: text),
          url.scheme == "https", ["x.com", "twitter.com"].contains(url.host() ?? ""),
          url.user() == nil, url.password() == nil, url.port == nil, url.query == nil,
          url.fragment == nil,
          url.path.split(separator: "/").count == 3,
          url.path.split(separator: "/").dropFirst().first == "status"
        else { throw .disallowedValue }
      }
      if let disclosure = fields["content_disclosure_options"] {
        guard let object = disclosure.objectValue,
          Set(object.keys).isSubset(of: ["ai_generated_disclosure", "advertising_disclosure"])
        else { throw .disallowedValue }
        if let ai = object["ai_generated_disclosure"],
          ai
            != .object([
              "has_ai_generated_media": .bool(true),
              "ai_generated_detection_source": .string("UserDeclared"),
            ])
        {
          throw .disallowedValue
        }
        if let paid = object["advertising_disclosure"],
          paid != .object(["is_paid_promotion": .bool(true)])
        {
          throw .disallowedValue
        }
      }
      if operation?.contains("Scheduled") == true,
        fields["in_reply_to_status_id"] != nil || fields["attachment_url"] != nil
      {
        throw .disallowedValue
      }
    }
  }
  private static func validID(_ value: JSONValue?) -> Bool {
    guard let text = value?.stringValue else { return false }
    return !text.isEmpty && text.utf8.count <= 256
      && !text.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
  }
  private static func validIDs(_ value: JSONValue?) -> Bool {
    guard let ids = value?.arrayValue else { return false }
    return ids.allSatisfy(validID) && Set(ids.compactMap(\.stringValue)).count == ids.count
  }
}
