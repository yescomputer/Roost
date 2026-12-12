import Foundation
public import RoostDomain
public import RoostIdentity

public enum UnsentDecodingError: Error, Sendable { case incomplete, duplicate, invalidTime }

public enum UnsentNormalizer {
  public static func list(_ data: JSONValue, kind: UnsentKind) throws -> [UnsentPost] {
    if let errors = data.at(["errors"]), errors != .array([]) {
      throw UnsentDecodingError.incomplete
    }
    let root = data.at(["data"]) ?? data
    let path =
      kind == .draft
      ? ["viewer", "draft_list", "response_data"] : ["viewer", "scheduled_tweet_list"]
    // The observed request has no cursor parameter: a cursor for further rows is not followed,
    // and the rows received are listed.
    guard let rows = root.at(path)?.arrayValue else { throw UnsentDecodingError.incomplete }
    var result: [UnsentPost] = []
    var seen: [String: UnsentPost] = [:]
    var isoDateParser = NormalizationISO8601DateParser()
    for row in rows {
      guard let id = row.at(["rest_id"])?.stringValue, UnsentContent.validID(id),
        var fields = row.at(["tweet_create_request"])?.objectValue
      else { throw UnsentDecodingError.incomplete }
      if let type = fields.removeValue(forKey: "type"), type != .string("PostTweetRequest") {
        fields["unsupported_request_type"] = type
      }
      let seconds: Int64?
      if kind == .scheduled, let value = row.at(["scheduling_info", "execute_at"]) {
        // The schedule is shown and sent back in whole seconds.
        guard let milliseconds = value.integerValue, milliseconds >= 0,
          milliseconds <= 253_402_300_799_000
        else { throw UnsentDecodingError.invalidTime }
        seconds = milliseconds / 1000
      } else {
        seconds = nil
      }
      let value = UnsentPost(
        id: id, kind: kind, content: UnsentContent(fields: fields), executeAtSeconds: seconds,
        state: kind == .scheduled ? ScheduledState(row.at(["scheduling_info", "state"])) : nil,
        authorID: row.at(["user_results", "result", "rest_id"])?.stringValue,
        savedAt: savedDate(row, isoDateParser: &isoDateParser))
      if let previous = seen[id] {
        guard previous == value else { throw UnsentDecodingError.duplicate }
        continue
      }
      seen[id] = value
      result.append(value)
    }
    if kind == .scheduled {
      result.sort {
        ($0.executeAtSeconds ?? Int64.max, $0.id) < ($1.executeAtSeconds ?? Int64.max, $1.id)
      }
    }
    return result
  }
  private static let savedDateFields: [(path: [String], allowsMilliseconds: Bool)] = [
    (["updated_at_ms"], true),
    (["updated_at"], false),
    (["created_at_ms"], true),
    (["created_at"], false),
  ]

  /// Optional metadata never comes from the opaque object ID or this device's clock.
  private static func savedDate(
    _ row: JSONValue, isoDateParser: inout NormalizationISO8601DateParser
  ) -> Date? {
    for field in savedDateFields {
      guard let value = row.at(field.path) else { continue }
      if field.allowsMilliseconds, let milliseconds = value.integerValue,
        milliseconds > 0, milliseconds <= 253_402_300_799_000
      {
        return Date(timeIntervalSince1970: Double(milliseconds) / 1000)
      }
      if let text = value.stringValue, let date = isoDateParser.parse(text) {
        return date
      }
    }
    return nil
  }
}
