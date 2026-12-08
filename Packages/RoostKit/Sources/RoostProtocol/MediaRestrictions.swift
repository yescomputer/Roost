import Foundation
import RoostIdentity

extension NormalizationState {
  static func downloadPermission(_ post: JSONValue, item: JSONValue, rawID: String?) -> Bool? {
    var candidates = [item]
    if let rawID {
      for path in [
        ["legacy", "entities", "media"], ["legacy", "extended_entities", "media"],
        ["entities", "media"], ["extended_entities", "media"],
      ] {
        candidates += (post.at(path)?.arrayValue ?? []).filter {
          $0.at(["id_str"])?.stringValue == rawID
        }
      }
    }
    let values = candidates.compactMap {
      $0.at(["allow_download_status", "allow_download"])?.boolValue
    }
    return values.contains(false) ? false : (values.contains(true) ? true : nil)
  }
}
