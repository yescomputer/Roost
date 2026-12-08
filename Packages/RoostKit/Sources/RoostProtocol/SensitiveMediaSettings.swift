public import RoostDomain
public import RoostIdentity

extension SensitiveMediaSettings {
  public static func account(_ data: JSONValue) throws -> Bool {
    guard let value = data.at(["display_sensitive_media"])?.boolValue else {
      throw SettingsReadError.missingValue
    }
    return value
  }
  public static func policies(_ data: JSONValue, userID: String) throws -> Self {
    guard let user = data.at(["viewer", "user_results", "result"]),
      user.at(["rest_id"])?.stringValue == userID,
      let settings = user.at(["sensitive_media_settings"]), settings.objectValue != nil
    else { throw SettingsReadError.missingValue }
    let values = settings.at(["sensitive_media_settings"])
    func policy(_ key: String) -> Policy? {
      values?.at([key])?.stringValue.flatMap(Policy.init(rawValue:))
    }
    return Self(
      canAllow: settings.at(["can_user_allow_sensitive_content"])?.boolValue,
      adult: policy("view_adult_content"), other: policy("view_other_content"),
      violent: policy("view_violent_content"))
  }
}
