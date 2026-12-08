public import RoostIdentity

/// Mute's `"Done"` acknowledgement confirms the change without a later list read.
public enum ListAppearanceAcknowledgment {
  public static func mute(_ data: JSONValue) throws {
    guard data.at(["errors"]) == nil, data.at(["list"])?.stringValue == "Done" else {
      throw NormalizationError.malformedInstructions
    }
  }
  public static func downloadPreference(_ data: JSONValue) throws -> Bool {
    guard data.at(["errors"]) == nil,
      let value = data.at(["user_preferences", "allow_video_downloads"])?.boolValue
    else { throw NormalizationError.malformedInstructions }
    return value
  }
  public static func emptySafetyACK(status: Int, body: String?) throws {
    guard status == 200, body == "" else { throw NormalizationError.malformedInstructions }
  }
}
