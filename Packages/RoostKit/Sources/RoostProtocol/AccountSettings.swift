public import RoostIdentity

public enum SettingsReadError: Error, Sendable, Equatable { case missingValue, unrecognizedValue }

/// X-REST-01 universal quality filtering. Only an explicit enabled / disabled value is a reading;
/// a missing or unrecognized field is a failed read and never means "disabled".
public enum QualityFilterSetting {
  /// The field the settings read returns. The snapshot calls it `universal_quality_filtering`;
  /// X's web client reads it as this field (observed 2026-09-26, X-REST-01.web.1).
  public static let field = "universal_quality_filtering_enabled"
  /// The write field used by the independently confirmed notification settings service.
  public static let formField = "universal_quality_filtering"

  public static func parse(_ response: JSONValue) throws(SettingsReadError) -> Bool {
    guard response.at(["errors"]) == nil else { throw .unrecognizedValue }
    guard let raw = response.at([field]) else { throw .missingValue }
    switch raw.stringValue {
    case "enabled": return true
    case "disabled": return false
    default: throw .unrecognizedValue
    }
  }

  public static func formValue(_ enabled: Bool) -> String { enabled ? "enabled" : "disabled" }
}
