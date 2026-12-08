import Foundation
import RoostIdentity

/// Closed observed forms. No caller can turn a single-toggle edit into a batch mutation.
enum NotificationRequestValidation {
  static func validate(operation: String, method: String, values: [String: JSONValue])
    throws(ReviewedEndpointError)
  {
    switch operation {
    case "advanced_filters":
      if method == "GET" {
        guard values.isEmpty else { throw .disallowedValue }
        return
      }
      let keys: Set<String> = [
        "filter_not_following", "filter_not_followed_by", "filter_new_users",
        "filter_default_profile_image", "filter_no_confirmed_email", "filter_no_confirmed_phone",
      ]
      guard values.count == 1, Set(values.keys).isSubset(of: keys),
        values.values.allSatisfy({ $0 == .string("true") || $0 == .string("false") })
      else { throw .disallowedValue }
    case "MutedKeywordsCreate", "MutedKeywordsUpdate", "MutedKeywordsDestroy":
      let create = operation == "MutedKeywordsCreate"
      let destroy = operation == "MutedKeywordsDestroy"
      let expected: Set<String> =
        destroy
        ? ["ids"] : [create ? "keyword" : "id", "mute_surfaces", "mute_options", "duration"]
      let preservesExpiry = !create && !destroy && values["duration"] == nil
      guard Set(values.keys) == (preservesExpiry ? expected.subtracting(["duration"]) : expected)
      else { throw .disallowedValue }
      let key = destroy ? "ids" : create ? "keyword" : "id"
      guard let text = values[key]?.stringValue,
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
        text.utf8.count <= (create ? 16_384 : 1024),
        !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
        !create || text.count <= 140
      else { throw .disallowedValue }
      if destroy {
        guard !text.contains(",") else { throw .disallowedValue }
        return
      }
      guard let raw = values["mute_surfaces"]?.stringValue else { throw .disallowedValue }
      let surfaces = raw.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
      guard !surfaces.isEmpty, Set(surfaces).count == surfaces.count,
        Set(surfaces).isSubset(of: ["notifications", "home_timeline", "tweet_replies"]),
        ["", "exclude_following_accounts"].contains(
          values["mute_options"]?.stringValue ?? "INVALID"),
        preservesExpiry
          || ["", "86400000", "604800000", "2592000000"].contains(
            values["duration"]?.stringValue ?? "INVALID")
      else { throw .disallowedValue }
    default: return
    }
  }
}
