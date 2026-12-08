public import RoostDomain
public import RoostIdentity

extension SearchSafety {
  public static func decode(_ data: JSONValue) throws -> Self {
    guard data.at(["errors"]) == nil,
      let blocking = data.at(["optInBlocking"])?.boolValue,
      let filtering = data.at(["optInFiltering"])?.boolValue
    else { throw NormalizationError.malformedInstructions }
    return Self(optInBlocking: blocking, optInFiltering: filtering)
  }
}
