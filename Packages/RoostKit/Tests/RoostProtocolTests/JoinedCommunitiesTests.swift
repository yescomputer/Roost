import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import RoostText
import Testing

/// The account's joined communities as X returned them on 2026-09-28 (RWEB-011, CarouselQuery):
/// one community under community_memberships_slice, without a member count.
struct JoinedCommunitiesTests {
  @Test(arguments: [
    "communities-roost-1", "communities-roost-2", "communities-roost-3", "communities-web",
  ])
  func recordedMembershipsReadAsOneCommunity(_ name: String) throws {
    let url = try #require(
      Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures/RWEB-011")
    )
    let fixture = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
    #expect(fixture.at(["contractID"]) == .string("RWEB-011"))
    let data = try #require(fixture.at(["payload"]))
    let query = QueryIdentity(
      account: AccountID(userID: "fixture-account"), timeline: .communities,
      owner: "fixture-account")
    let batch = try CommunityMembershipNormalizer.normalize(
      data,
      profile: try NormalizationProfile(
        name: "RWEB-011.web.1", version: 1,
        timelinePath: ["viewer_v2", "user_results", "result", "community_memberships_slice"],
        indexUnit: .unicodeScalar),
      context: NormalizationContext(query: query, direction: .refresh, responseRevision: name))
    #expect(batch.issues.isEmpty)
    guard case .add(let entries) = batch.patch.instructions.last,
      case .item(.community(let community))? = entries.first?.content
    else {
      Issue.record("No community")
      return
    }
    #expect(entries.count == 1)
    #expect(community.id.hasPrefix("synthetic-") && community.memberCount == nil)
    #expect(batch.patch.instructions.first == .clear && batch.patch.cursors.isEmpty)
  }
}
