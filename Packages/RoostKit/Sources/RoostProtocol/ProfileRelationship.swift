public import RoostDomain
public import RoostIdentity

extension ProfileRelationship {
  public static func decode(_ response: JSONValue, owner: AccountRef, target: UserIdentity) throws
    -> Self
  {
    guard case .array(let rows) = response, rows.count == 1,
      rows[0].at(["errors"])?.arrayValue?.isEmpty != false,
      let relation = rows[0].at(["relationship"]),
      relation.at(["source", "id_str"])?.stringValue == owner.id.userID,
      relation.at(["target", "id_str"])?.stringValue == target.userID,
      owner.id.provider == target.provider
    else { throw NormalizationError.unexpectedIdentity }
    return Self(
      source: UserIdentity(provider: owner.id.provider, userID: owner.id.userID), target: target,
      following: relation.at(["source", "following"])?.boolValue,
      wantRetweets: relation.at(["source", "want_retweets"])?.boolValue)
  }
}
