public import RoostDomain
public import RoostIdentity

/// A response's `feedbackActions` read as trend choices, parsed once per response.
struct TrendFeedbackTable: Sendable {
  /// Valid choices by key; nil for a malformed list.
  let choices: [String: TrendFeedbackMenu.Choice]?
  /// Keys that appear more than once; none of them is offered.
  let duplicates: Set<String>

  init(_ actions: JSONValue?) {
    guard let rows = actions?.arrayValue, rows.count <= 4096 else {
      choices = nil
      duplicates = []
      return
    }
    var parsed: [String: TrendFeedbackMenu.Choice] = [:]
    var seen: Set<String> = []
    var duplicates: Set<String> = []
    for row in rows {
      guard let key = row.at(["key"])?.stringValue else { continue }
      if !seen.insert(key).inserted {
        duplicates.insert(key)
        continue
      }
      guard let value = row.at(["value"]),
        value.at(["feedbackType"])?.stringValue == "SeeFewer",
        let url = value.at(["feedbackUrl"])?.stringValue,
        let kind = TrendFeedbackKind.allCases.first(where: {
          url == "/2/guide/insert_feedback/" + $0.rawValue + ".json"
        }), let prompt = ExploreWire.text(value.at(["prompt"])), prompt.utf8.count <= 4096,
        let confirmation = ExploreWire.text(value.at(["confirmation"])),
        confirmation.utf8.count <= 4096
      else { continue }
      parsed[key] = TrendFeedbackMenu.Choice(
        id: key, kind: kind, type: "SeeFewer", prompt: prompt, confirmation: confirmation)
    }
    choices = parsed
    self.duplicates = duplicates
  }
}

extension TrendFeedbackMenu {
  public static func decode(info: JSONValue?, actions: JSONValue?) -> Self? {
    decode(info: info, table: TrendFeedbackTable(actions))
  }

  static func decode(info: JSONValue?, table: TrendFeedbackTable) -> Self? {
    guard let info, let keys = info.at(["feedbackKeys"])?.arrayValue,
      !keys.isEmpty, keys.count <= 16, keys.allSatisfy({ $0.stringValue != nil }),
      let metadata = info.at(["feedbackMetadata"])?.stringValue,
      ExploreWire.identifier(metadata), let parsed = table.choices
    else { return nil }
    let ids = keys.compactMap(\.stringValue)
    guard Set(ids).count == ids.count else { return nil }
    let choices = ids.filter { !table.duplicates.contains($0) }.compactMap { parsed[$0] }
    return choices.isEmpty ? nil : Self(metadata: metadata, choices: choices)
  }
}
