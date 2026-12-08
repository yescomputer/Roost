import Foundation
import RoostDomain
import RoostIdentity
import RoostText

extension NormalizationState {
  /// New web notifications wrap targets in their template. Unknown objects are not posts.
  mutating func notificationTargets(_ value: JSONValue, owner: String) throws -> [PostReference] {
    let raw = value.at(["template", "target_objects"]) ?? value.at(["target_tweets_results"])
    guard let raw, raw != .null else { return [] }
    guard let items = raw.arrayValue else {
      issue(.invalidItem, [owner, "targets"])
      return []
    }
    if items.count > profile.maximumEntries { issue(.budgetExceeded, [owner, "targets"]) }
    var targets: [PostReference] = []
    for item in items.prefix(profile.maximumEntries) {
      try Task.checkCancellation()
      let wrapper = item.at(["tweet_results"]) ?? item
      let result = wrapper.at(["result"]) ?? wrapper
      guard let kind = type(result),
        [
          "Tweet", "TweetPreviewDisplay", "TweetWithVisibilityResults", "TweetUnavailable",
          "TweetTombstone",
        ].contains(kind)
      else {
        issue(.unknownType, [owner, "targets"])
        continue
      }
      targets.append(try post(wrapper))
    }
    return targets
  }
  /// Fields declared by TimelineNotificationFragment; absent metadata stays absent.
  mutating func notificationActors(_ raw: JSONValue?, owner: String) -> [UserIdentity]? {
    guard let raw, raw != .null else { return nil }
    guard let actors = raw.arrayValue else {
      issue(.invalidItem, [owner, "template", "from_users"])
      return nil
    }
    if actors.count > profile.maximumEntries {
      issue(.budgetExceeded, [owner, "template", "from_users"])
    }
    var ids: [UserIdentity] = []
    for reference in actors.prefix(profile.maximumEntries) {
      if let value = reference.at(["user_results"]), let id = user(value), !ids.contains(id) {
        ids.append(id)
      }
    }
    return ids
  }
  mutating func notificationTimestamp(_ raw: JSONValue?, owner: String) -> Date? {
    guard let raw, raw != .null else { return nil }
    if let string = raw.stringValue, string.contains("T") {
      let formatter = ISO8601DateFormatter()
      formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
      if let date = formatter.date(from: string) { return date }
      formatter.formatOptions = [.withInternetDateTime]
      if let date = formatter.date(from: string) { return date }
    }
    let milliseconds: Double?
    if let integer = raw.integerValue {
      milliseconds = Double(integer)
    } else if let string = raw.stringValue, !string.isEmpty,
      string.utf8.allSatisfy({ (48...57).contains($0) })
    {
      milliseconds = Double(string)
    } else {
      milliseconds = nil
    }
    guard let milliseconds, milliseconds.isFinite, milliseconds > 0,
      milliseconds.rounded(.towardZero) == milliseconds, milliseconds <= 253_402_300_799_000
    else {
      issue(.invalidItem, [owner, "timestamp_ms"])
      return nil
    }
    return Date(timeIntervalSince1970: milliseconds / 1000)
  }

  /// TimelineRichText uses a flat entity list, not a post's grouped entity dictionaries.
  /// Keep the supplied text and coordinates; TextRenderer checks ranges and safe URLs.
  mutating func notificationMessage(_ raw: JSONValue?, owner: String) throws -> TextDocument? {
    guard let raw, raw != .null else { return nil }
    let path = [owner, "rich_message"]
    guard let text = raw.at(["text"])?.stringValue else {
      issue(.invalidItem, path + ["text"])
      return nil
    }
    let revision = context.responseRevision + ":" + owner
    var entities: [TextEntity] = []
    if let list = raw.at(["entities"]), list != .null {
      if let items = list.arrayValue {
        if items.count > profile.maximumEntries { issue(.budgetExceeded, path + ["entities"]) }
        for item in items.prefix(profile.maximumEntries) {
          try Task.checkCancellation()
          if let entity = notificationEntity(item, revision: revision, path: path + ["entities"]) {
            entities.append(entity)
          }
        }
      } else {
        issue(.invalidItem, path + ["entities"])
      }
    }
    return TextDocument(
      rawText: text, textRevision: revision, indexUnit: profile.indexUnit, entities: entities)
  }

  private mutating func notificationEntity(_ raw: JSONValue, revision: String, path: [String])
    -> TextEntity?
  {
    // X's web notifications spell the offsets fromIndex / toIndex.
    guard
      let start = pick(raw, [["from_index"], ["fromIndex"]])?.integerValue.flatMap(
        Int.init(exactly:)),
      let end = pick(raw, [["to_index"], ["toIndex"]])?.integerValue.flatMap(Int.init(exactly:))
    else {
      issue(.invalidItem, path + ["indices"])
      return nil
    }
    // The snapshot declares the format field but does not enumerate its values. Leave any
    // supplied formatting explicit in diagnostics instead of guessing its presentation.
    if let format = raw.at(["format"]), format != .null {
      issue(.unknownType, path + ["format"])
    }
    guard let reference = raw.at(["ref"]), reference != .null else { return nil }
    let range = TextOffsets(start, end)
    switch type(reference) {
    case "TimelineUrl", "TimelineRichTextList":
      guard let url = reference.at(["url"])?.stringValue else {
        issue(.invalidItem, path + ["ref", "url"])
        return nil
      }
      return TextEntity(range: range, kind: .url, textRevision: revision, rawURL: url)
    case "TimelineRichTextUser", "TimelineRichTextMention":
      let id = reference.at(["user_results", "rest_id"])?.stringValue
      let name = reference.at(["screen_name"])?.stringValue
      guard id?.isEmpty == false || name?.isEmpty == false else {
        issue(.missingIdentity, path + ["ref", "user_results"])
        return nil
      }
      return TextEntity(
        range: range, kind: .mention, textRevision: revision,
        value: name?.isEmpty == false ? name : nil, targetID: id?.isEmpty == false ? id : nil)
    case "TimelineRichTextHashtag", "TimelineRichTextCashtag":
      guard let text = reference.at(["text"])?.stringValue, !text.isEmpty else {
        issue(.invalidItem, path + ["ref", "text"])
        return nil
      }
      return TextEntity(
        range: range, kind: type(reference) == "TimelineRichTextHashtag" ? .hashtag : .cashtag,
        textRevision: revision, value: text)
    default:
      issue(.unknownType, path + ["ref", "__typename"])
      return nil
    }
  }
}
