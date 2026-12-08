public import Foundation
import RoostDomain
public import RoostIdentity

public enum ExploreSettingsAcknowledgement {
  /// This endpoint returns zero bytes. A nonempty response is not an acknowledgement.
  public static func decode(_ body: Data?) throws {
    guard let body, body.isEmpty else { throw ExploreError.incomplete }
  }
}

public enum TrendFeedbackAcknowledgement {
  public static func decode(_ value: JSONValue) throws {
    guard value == .bool(true) else { throw ExploreError.incomplete }
  }
}
