import Foundation
public import RoostDomain
public import RoostIdentity
import RoostText

/// The exact community header remains the membership source. No undocumented canPost flag
/// is synthesized: membership is a prerequisite, while CreateTweet checks posting permission.
public enum CommunityPostingProtocol {
  public static func community(
    _ response: JSONValue, requestedID: String, owner: AccountID
  ) throws -> CommunitySummary {
    let path = ["communityResults", "result"]
    guard let raw = response.at(path), raw.at(["__typename"]) == .string("Community"),
      raw.at(["id_str"]) == .string(requestedID)
    else { throw NormalizationError.unexpectedIdentity }
    let profile = try NormalizationProfile(
      name: "community-posting", version: 1, timelinePath: path, indexUnit: .unicodeScalar)
    var state = NormalizationState(
      profile: profile,
      context: NormalizationContext(
        query: QueryIdentity(account: owner, timeline: .community, owner: requestedID),
        direction: .refresh, responseRevision: "community-posting"))
    // A community without rules omits them; rules that are present must all be readable.
    let rules = raw.at(["rules"])?.arrayValue ?? []
    guard let community = state.community(raw, path: path), community.id == requestedID,
      rules.count <= 100, (community.rules?.count ?? 0) == rules.count,
      community.rules?.allSatisfy({
        !$0.name.isEmpty && $0.name.utf8.count <= 4096
          && ($0.description?.utf8.count ?? 0) <= 16_384
      }) ?? true
    else { throw NormalizationError.malformedInstructions }
    return community
  }

  /// Members, moderators and admins can all post; an admin's header has no leave action.
  public static func membershipIsConfirmed(_ response: JSONValue) -> Bool {
    let path = ["communityResults", "result"]
    guard response.at(path + ["__typename"]) == .string("Community"),
      response.at(path + ["id_str"])?.stringValue?.isEmpty == false,
      let role = response.at(path + ["role"])?.stringValue
    else { return false }
    return ["Member", "Moderator", "Admin"].contains(role)
  }
}
