public import RoostDomain
public import RoostIdentity
import RoostText

/// Reuses the list decoder without accepting a matching display name as stable identity.
public enum ListManagementProtocol {
  public static func isDeletionAcknowledged(_ data: JSONValue) -> Bool {
    data.at(["list_delete"])?.stringValue == "Done"
  }
  public static func list(
    _ response: JSONValue, path: [String], owner: AccountID, requestedID: String? = nil
  ) throws -> ListSummary {
    let profile = try NormalizationProfile(
      name: "list-management", version: 1, timelinePath: path, indexUnit: .unicodeScalar)
    let context = NormalizationContext(
      query: QueryIdentity(account: owner, timeline: .list, owner: requestedID),
      direction: .refresh, responseRevision: "list-management")
    var state = NormalizationState(profile: profile, context: context)
    guard let list = state.list(response.at(path), path: path),
      requestedID.map({ $0 == list.id }) ?? true,
      !list.id.isEmpty, list.isPrivate != nil, list.ownerID != nil
    else { throw NormalizationError.unexpectedIdentity }
    return list
  }
}
