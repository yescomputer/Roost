import Foundation
public import RoostDomain
public import RoostIdentity

extension MutedKeyword {
  public static func list(_ data: JSONValue) throws -> [Self] {
    try NotificationFilterWire.object(data)
    guard let values = data.at(["muted_keywords"])?.arrayValue else {
      throw NotificationFilterError.malformed
    }
    var ids: Set<String> = []
    return try values.map { value in
      guard let id = value.at(["id"])?.stringValue, !id.isEmpty, id.utf8.count <= 1024,
        let keyword = value.at(["keyword"])?.stringValue, !keyword.isEmpty,
        keyword.utf8.count <= 16_384
      else { throw NotificationFilterError.malformed }
      guard ids.insert(id).inserted else { throw NotificationFilterError.conflict }
      let created = try NotificationFilterWire.time(value.at(["created_at"]))
      let start = try NotificationFilterWire.time(value.at(["valid_from"]))
      let until = try NotificationFilterWire.time(value.at(["valid_until"]))
      if let created, let until, until < created { throw NotificationFilterError.malformed }
      if let start, let until, until < start { throw NotificationFilterError.malformed }
      return Self(
        id: id, keyword: keyword,
        surfaces: try NotificationFilterWire.strings(value.at(["mute_surfaces"])),
        options: try NotificationFilterWire.strings(value.at(["mute_options"])),
        createdAt: created, validFrom: start, validUntil: until,
        expiryKnown: value.at(["valid_until"]) != nil,
        startKnown: value.at(["valid_from"]) != nil, unresolvedFields: nil)
    }
  }
}

extension AdvancedNotificationFilters {
  public static func decode(_ data: JSONValue) throws -> Self {
    try NotificationFilterWire.object(data)
    var values: [String: Bool] = [:]
    for field in AdvancedNotificationFilter.allCases {
      guard let value = data.at([field.rawValue])?.boolValue else {
        throw NotificationFilterError.incomplete
      }
      values[field.rawValue] = value
    }
    return try Self(values: values)
  }
}

extension CommunityNotificationSettings {
  /// The settings must not name another community. The opaque `id` is read only when it
  /// decodes to a `Type:identifier` pair; its exact encoding is not a contract.
  public static func decode(_ data: JSONValue, communityID: String) throws -> Self {
    let result = data.at(["communityResults", "result"])
    let direct = result?.at(["id_str"])?.stringValue ?? result?.at(["rest_id"])?.stringValue
    let relay = result?.at(["id"])?.stringValue
      .flatMap { Data(base64Encoded: $0) }
      .flatMap { String(data: $0, encoding: .utf8) }
      .flatMap { $0.split(separator: ":", maxSplits: 1).last.map(String.init) }
    guard !communityID.isEmpty, direct.map({ $0 == communityID }) ?? true,
      relay.map({ $0 == communityID }) ?? true
    else { throw NotificationFilterError.incomplete }
    return try decode(data)
  }

  public static func decode(_ data: JSONValue) throws -> Self {
    try NotificationFilterWire.object(data)
    guard let values = data.at(["communityResults", "result", "notification_settings"])?.arrayValue
    else { throw NotificationFilterError.incomplete }
    var fields: [String: String] = [:]
    for row in values {
      guard let type = row.at(["notification_type"])?.stringValue,
        let setting = row.at(["notification_setting"])?.stringValue
      else { throw NotificationFilterError.malformed }
      if let previous = fields[type], previous != setting { throw NotificationFilterError.conflict }
      fields[type] = setting
    }
    let pinned = fields["PinnedTweet"]
    return Self(
      pinnedTweet: pinned == "Enabled" ? true : pinned == "Disabled" ? false : nil,
      spaceStarted: fields["SpaceStarted"])
  }
}

extension JoinedCommunity {
  public static func inventory(_ data: JSONValue) throws -> [Self] {
    try NotificationFilterWire.object(data)
    guard let slice = data.at(["viewer", "user_results", "result", "community_memberships_slice"]),
      let rows = slice.at(["items_results"])?.arrayValue
    else { throw NotificationFilterError.incomplete }
    // The observed request has no cursor parameter: a further slice (`slice_info` with a
    // cursor) is not requested, and the first slice is shown. Members, moderators and admins
    // are listed; another row or a repeat is skipped.
    var ids: Set<String> = []
    return rows.compactMap { row in
      guard let value = row.at(["result"]),
        let id = value.at(["id_str"])?.stringValue, !id.isEmpty,
        let name = value.at(["name"])?.stringValue,
        ["Member", "Moderator", "Admin"].contains(value.at(["role"])?.stringValue ?? "")
          || value.at(["actions", "join_action_result", "reason"])?.stringValue
            == "ViewerIsMember",
        ids.insert(id).inserted
      else { return nil }
      return Self(id: id, name: name)
    }
  }
}

public enum NotificationFilterWire {
  public static func object(_ data: JSONValue) throws {
    guard data.objectValue != nil, data.at(["errors"]) == nil else {
      throw NotificationFilterError.malformed
    }
  }
  public static func discouraged(_ data: JSONValue) throws -> [String] {
    try object(data)
    guard let values = try strings(data.at(["discouraged_keywords"])) else {
      throw NotificationFilterError.incomplete
    }
    return Array(Set(values)).sorted()
  }
  static func strings(_ value: JSONValue?) throws -> [String]? {
    guard let value, value != .null else { return nil }
    guard let values = value.arrayValue else { throw NotificationFilterError.malformed }
    return try values.map {
      guard let text = $0.stringValue else { throw NotificationFilterError.malformed }
      return text
    }
  }
  static func time(_ value: JSONValue?) throws -> Int64? {
    guard let value, value != .null else { return nil }
    // Official timestamps are decimal millisecond strings, never floating point seconds.
    guard let text = value.stringValue, !text.isEmpty,
      text.utf8.allSatisfy({ (48...57).contains($0) }), let ms = Int64(text),
      (0...253_402_300_799_999).contains(ms)
    else { throw NotificationFilterError.malformed }
    return ms
  }
}
