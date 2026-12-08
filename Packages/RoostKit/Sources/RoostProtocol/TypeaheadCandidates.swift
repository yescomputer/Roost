import Foundation
public import RoostDomain
public import RoostIdentity
import RoostLinks

public enum TypeaheadDecodingError: Error, Sendable, Equatable {
  /// The answer carried no usable candidate lists (for example an error body).
  case unusable
}

/// Reads the observed response of X-REST-24 (2026-10-20). Users go through the same identity
/// and username rules as the rest of the app; a partial or unknown category is not invented.
public enum TypeaheadNormalizer {
  public static func decode(_ data: JSONValue, context: TypeaheadContext, query: String) throws
    -> TypeaheadResults
  {
    guard data.objectValue != nil else { throw TypeaheadDecodingError.unusable }
    if let errors = data.at(["errors"])?.arrayValue, !errors.isEmpty {
      throw TypeaheadDecodingError.unusable
    }
    let userRows = data.at(["users"])?.arrayValue
    let topicRows = data.at(["topics"])?.arrayValue
    guard userRows != nil || topicRows != nil else { throw TypeaheadDecodingError.unusable }
    // Every row of a person counts towards eligibility, including a partial one that cannot
    // be shown on its own: a stated refusal is never dropped because its row lacked a handle.
    var order: [String] = []
    var eligibility: [String: Bool?] = [:]
    var display: [String: (name: String?, username: String)] = [:]
    var avatars: [String: URL] = [:]
    for row in userRows ?? [] {
      guard let id = row.at(["id_str"])?.stringValue, !id.isEmpty else { continue }
      if let url = SafeTextURL.parse(row.at(["profile_image_url_https"])?.stringValue),
        url.scheme == "https"
      {
        avatars[id] = url
      }
      if eligibility[id] == nil, !order.contains(id) { order.append(id) }
      eligibility[id] = TypeaheadUser.merge(
        eligibility[id] ?? nil, row.at(["can_media_tag"])?.boolValue)
      if display[id] == nil, let username = row.at(["screen_name"])?.stringValue,
        !username.isEmpty
      {
        display[id] = (row.at(["name"])?.stringValue, username)
      }
    }
    var users: [TypeaheadUser] = []
    for id in order {
      guard let shown = display[id],
        let user = TypeaheadUser(
          id: UserIdentity(userID: id), name: shown.name, username: shown.username,
          mediaTagging: eligibility[id] ?? nil, avatarURL: avatars[id])
      else { continue }
      users.append(user)
    }
    var topics: [TypeaheadTopic] = []
    var seenTopics: Set<String> = []
    for row in topicRows ?? [] {
      guard let raw = row.at(["topic"])?.stringValue, let topic = TypeaheadTopic(topic: raw),
        seenTopics.insert(topic.topic.lowercased()).inserted
      else { continue }
      topics.append(topic)
    }
    return TypeaheadResults(context: context, query: query, users: users, topics: topics)
  }
}
