import Foundation
public import RoostDomain
public import RoostIdentity

/// A response's `feedbackActions`, parsed once and shared by every entry that refers to them.
struct TimelineFeedbackTable: Sendable {
  /// Valid actions by key, without keys that appear more than once; nil for a malformed list.
  let actions: [String: TimelineFeedback.Action]?

  init(_ raw: JSONValue?) {
    guard let rows = raw?.arrayValue, rows.count <= 4096 else {
      actions = nil
      return
    }
    var parsed: [String: TimelineFeedback.Action] = [:]
    var duplicate: Set<String> = []
    var encountered: Set<String> = []
    for row in rows {
      guard let key = row.at(["key"])?.stringValue, !key.isEmpty, key.utf8.count <= 256 else {
        continue
      }
      if !encountered.insert(key).inserted {
        duplicate.insert(key)
        continue
      }
      guard let value = row.at(["value"]), let action = TimelineFeedback.action(key, value)
      else { continue }
      parsed[key] = action
    }
    for key in duplicate { parsed[key] = nil }
    actions = parsed
  }
}

extension TimelineFeedback {
  public static func decode(keys: JSONValue?, actions raw: JSONValue?) -> Self? {
    decode(keys: keys, table: TimelineFeedbackTable(raw))
  }

  static func decode(keys: JSONValue?, table: TimelineFeedbackTable) -> Self? {
    guard let roots = keys?.arrayValue?.compactMap(\.stringValue), !roots.isEmpty,
      roots.count == keys?.arrayValue?.count, roots.count <= 16,
      Set(roots).count == roots.count, let parsed = table.actions
    else { return nil }
    var kept: [String: Action] = [:]
    func visit(_ key: String, path: Set<String>) -> Bool {
      guard path.count < 8, !path.contains(key), let action = parsed[key], kept.count < 64 else {
        return false
      }
      for child in action.childKeys where !visit(child, path: path.union([key])) { return false }
      kept[key] = action
      return true
    }
    guard roots.allSatisfy({ visit($0, path: []) }) else { return nil }
    return Self(roots: roots, actions: kept)
  }

  fileprivate static func action(_ key: String, _ value: JSONValue) -> Action? {
    guard let type = value.at(["feedbackType"])?.stringValue,
      !type.isEmpty, type.utf8.count <= 64,
      type.utf8.allSatisfy({
        (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 95
      }),
      let prompt = value.at(["prompt"])?.stringValue, !prompt.isEmpty, prompt.utf8.count <= 4096,
      let confirmation = value.at(["confirmation"])?.stringValue, !confirmation.isEmpty,
      confirmation.utf8.count <= 4096,
      let url = value.at(["feedbackUrl"])?.stringValue,
      let query = safeQuery(url, type: type)
    else { return nil }
    let children = value.at(["childKeys"])?.arrayValue?.compactMap(\.stringValue) ?? []
    guard children.count <= 16, Set(children).count == children.count,
      value.at(["childKeys"]) == nil
        || value.at(["childKeys"])?.arrayValue?.count == children.count
    else { return nil }
    return Action(
      id: key, type: type, prompt: prompt, confirmation: confirmation, childKeys: children,
      hasUndo: value.at(["hasUndoAction"])?.boolValue == true,
      encodedFeedbackRequest: value.at(["encodedFeedbackRequest"])?.stringValue,
      percentEncodedQuery: query)
  }

  private static func safeQuery(_ raw: String, type: String) -> String? {
    guard raw.utf8.count <= 32_768, raw.hasPrefix("/2/timeline/feedback.json?"),
      let url = URLComponents(string: raw), url.scheme == nil, url.host == nil,
      url.fragment == nil, url.path == "/2/timeline/feedback.json",
      let items = url.queryItems, items.count == 2,
      Set(items.map(\.name)) == ["feedback_type", "action_metadata"],
      items.first(where: { $0.name == "feedback_type" })?.value == type,
      let metadata = items.first(where: { $0.name == "action_metadata" })?.value,
      !metadata.isEmpty, metadata.utf8.count <= 16_384
    else { return nil }
    return url.percentEncodedQuery
  }
}
