public import RoostDomain
public import RoostIdentity

extension ContentDisclosure {
  /// A complete post object omits the field when it has no declaration; that is a clear.
  public static func decodeTweet(_ tweet: JSONValue) -> FieldInput<ContentDisclosure> {
    guard let value = tweet.at(["content_disclosure"]) else { return .null }
    return decode(value)
  }

  /// Missing is not stated; null is an explicitly cleared declaration; malformed is not stated.
  public static func decode(_ value: JSONValue?) -> FieldInput<ContentDisclosure> {
    guard let value else { return .missing }
    if value == .null { return .null }
    guard let object = value.objectValue,
      object.keys.allSatisfy({ $0.utf8.count <= 128 })
    else { return .missing }
    var paid = false
    if let advertising = object["advertising_disclosure"] {
      guard advertising.objectValue != nil else { return .missing }
      if let raw = advertising.at(["is_paid_promotion"]), raw != .null {
        guard let value = raw.boolValue else { return .missing }
        paid = value
      }
    }
    var ai = false
    var source: String?
    if let generated = object["ai_generated_disclosure"] {
      guard generated.objectValue != nil else { return .missing }
      if let raw = generated.at(["has_ai_generated_media"]), raw != .null {
        guard let value = raw.boolValue else { return .missing }
        ai = value
      }
      if let raw = generated.at(["ai_generated_detection_source"]), raw != .null {
        guard let value = raw.stringValue, !value.isEmpty, value.utf8.count <= 128 else {
          return .missing
        }
        source = value
      }
    }
    return .value(
      ContentDisclosure(paidPromotion: paid, aiGeneratedMedia: ai, aiDetectionSource: source))
  }
}
