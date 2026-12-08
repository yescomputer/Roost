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
        savedAt: savedDate(row))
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
  /// Optional metadata never comes from the opaque object ID or this device's clock.
  private static func savedDate(_ row: JSONValue) -> Date? {
    for key in ["updated_at_ms", "updated_at", "created_at_ms", "created_at"] {
      guard let value = row.at([key]) else { continue }
      if key.hasSuffix("_ms"), let milliseconds = value.integerValue,
        milliseconds > 0, milliseconds <= 253_402_300_799_000
      {
        return Date(timeIntervalSince1970: Double(milliseconds) / 1000)
      }
      if let text = value.stringValue {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        if let date = formatter.date(from: text) { return date }
      }
    }
    return nil
  }
}
