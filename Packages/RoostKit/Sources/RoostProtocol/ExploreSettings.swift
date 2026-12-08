public import RoostDomain
public import RoostIdentity

extension ExploreSettings {
  public static func decode(_ data: JSONValue) throws -> Self {
    guard data.objectValue != nil, data.at(["errors"]) == nil else {
      throw ExploreError.malformed
    }
    // Story and trend-format flags are not edited here; an absent one reads as off.
    let stories = data.at(["is_stories_available"])?.boolValue ?? false
    let unified = data.at(["is_unified_trends"])?.boolValue ?? false
    let fun = data.at(["use_fun_mode_stories"])?.boolValue ?? false
    guard let places = data.at(["places"])?.arrayValue,
      let current = data.at(["use_current_location"])?.boolValue,
      let personalized = data.at(["use_personalized_trends"])?.boolValue
    else { throw ExploreError.incomplete }
    guard places.count <= 128 else { throw ExploreError.incomplete }
    var ids: Set<String> = []
    for place in places {
      guard place.objectValue != nil,
        let id = place.at(["place_id"])?.stringValue, ExploreWire.identifier(id),
        id != "0", !id.contains(","),
        let name = place.at(["name"])?.stringValue, !name.isEmpty
      else { throw ExploreError.incomplete }
      guard ids.insert(id).inserted else { throw ExploreError.conflict }
    }
    return Self(
      isStoriesAvailable: stories, isUnifiedTrends: unified, places: places,
      useCurrentLocation: current, useFunModeStories: fun, usePersonalizedTrends: personalized)
  }
}
