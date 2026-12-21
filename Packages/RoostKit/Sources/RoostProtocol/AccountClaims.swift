public import RoostDomain
public import RoostIdentity

extension ComposeAccountClaims {
  /// Reads `GetUserClaims` (`RWEB-100`): the GraphQL `data` holds `viewer_v2.claims`, each claim
  /// with its `rest_id` and its `resources[].rest_id`. A viewer without `claims` holds none; an
  /// answer without a viewer object is not recognized.
  public static func decode(_ data: JSONValue) throws(ComposeCapabilitiesError) -> Self {
    guard data.at(["errors"]) == nil,
      let viewer = data.at(["viewer_v2"]) ?? data.at(["viewer"]), viewer.objectValue != nil
    else { throw .claimsUnrecognized }
    let claims: [JSONValue]
    switch viewer.at(["claims"]) {
    case nil, .null?: claims = []
    case .array(let items)?: claims = items
    default: throw .claimsUnrecognized
    }
    guard claims.count <= 256 else { throw .claimsUnrecognized }
    var claimIDs: [String] = []
    var resourceIDs: [String] = []
    for claim in claims {
      guard claim.objectValue != nil else { throw .claimsUnrecognized }
      if let id = claim.at(["rest_id"])?.stringValue { claimIDs.append(id) }
      guard let resources = claim.at(["resources"])?.arrayValue else { continue }
      guard resources.count <= 1_024 else { throw .claimsUnrecognized }
      resourceIDs += resources.compactMap { $0.at(["rest_id"])?.stringValue }
    }
    return ComposeAccountClaims(claimIDs: claimIDs, resourceIDs: resourceIDs)
  }
}
