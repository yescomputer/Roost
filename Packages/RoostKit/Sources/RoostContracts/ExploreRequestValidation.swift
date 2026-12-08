import Foundation
import RoostIdentity

enum ExploreRequestValidation {
  static func validate(operation: String, values: [String: JSONValue]) throws(ReviewedEndpointError)
  {
    if operation == "set_explore_settings" {
      guard values.count == 1, let (key, raw) = values.first, let value = raw.stringValue else {
        throw .disallowedValue
      }
      switch key {
      case "use_current_location", "use_personalized_trends":
        guard ["true", "false"].contains(value) else { throw .disallowedValue }
      case "places":
        if value == "0" { return }
        let ids = value.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        guard !ids.isEmpty, ids.count <= 128, Set(ids).count == ids.count,
          value.utf8.count <= 16_384,
          ids.allSatisfy({
            !$0.isEmpty && $0 != "0"
              && !$0.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
          })
        else { throw .disallowedValue }
      default: throw .disallowedValue
      }
    } else if operation == "TrendFeedback" {
      guard Set(values.keys) == ["feedback_type", "feedback_metadata", "undo"],
        values["feedback_type"] == .string("SeeFewer"),
        ["false", "true"].contains(values["undo"]?.stringValue ?? ""),
        let metadata = values["feedback_metadata"]?.stringValue, !metadata.isEmpty,
        metadata.utf8.count <= 16_384,
        !metadata.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
      else { throw .disallowedValue }
    }
  }
}
