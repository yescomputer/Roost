public import Foundation
public import RoostDomain
public import RoostIdentity

public enum PostActionDecodeError: Error, Sendable { case incomplete }

public enum PostActionAcknowledgement {
  public static func feedback(_ value: JSONValue) throws {
    guard value.at(["objects"]) == .object([:]), value.at(["response"]) == .object([:]),
      value.at(["errors"]) == nil
    else { throw PostActionDecodeError.incomplete }
  }
  /// The mute acknowledgement echoes the post; its legacy fields (text, counts, flags) are not
  /// needed to confirm which post it names.
  public static func conversation(_ value: JSONValue, post: PostIdentity) throws {
    guard value.at(["id_str"]) == .string(post.postID), value.at(["errors"]) == nil else {
      throw PostActionDecodeError.incomplete
    }
  }
}

extension PostAnalytics {
  public static func decode(_ data: JSONValue) throws -> Self {
    guard let grid = data.at(["tweet_result_by_rest_id", "result", "datapoints_grid"])?.arrayValue,
      grid.count <= 64
    else { throw PostActionDecodeError.incomplete }
    var seen: Set<String> = []
    let metrics = try grid.map { row -> Metric in
      guard let type = row.at(["metric_type"])?.stringValue, !type.isEmpty,
        type.utf8.count <= 80, seen.insert(type).inserted
      else { throw PostActionDecodeError.incomplete }
      let raw = row.at(["metric_value"])
      if let raw, raw != .null {
        guard let value = raw.integerValue, value >= 0 else {
          throw PostActionDecodeError.incomplete
        }
        return Metric(name: type, value: value)
      }
      return Metric(name: type, value: nil)
    }
    return Self(metrics: metrics)
  }

  public static func times(createdAt: Date, now: Date) throws -> [String: JSONValue] {
    guard createdAt.timeIntervalSince1970.isFinite, now.timeIntervalSince1970.isFinite,
      createdAt <= now, createdAt.timeIntervalSince1970 >= 0
    else { throw PostActionDecodeError.incomplete }
    let start = Date(timeIntervalSince1970: floor(createdAt.timeIntervalSince1970 / 3600) * 3600)
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return [
      "from_time": .string(formatter.string(from: start)),
      "first_48_hours_time": .string(formatter.string(from: start.addingTimeInterval(48 * 3600))),
      "to_time": .string(formatter.string(from: now)),
    ]
  }
}

/// Aliases in one response describe one conversation; a prohibition wins within that response.
nonisolated enum ConversationMuteField {
  static func value(_ post: JSONValue) -> Bool? {
    let values = [post.at(["legacy", "conversation_muted"]), post.at(["conversation_muted"])]
      .compactMap { $0?.boolValue }
    return values.contains(true) ? true : (values.contains(false) ? false : nil)
  }
}
