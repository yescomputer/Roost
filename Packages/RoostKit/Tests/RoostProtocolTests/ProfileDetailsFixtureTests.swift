import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import RoostText
import Testing

struct ProfileDetailsFixtureTests {
  @Test(arguments: [
    "userrepoststimeline-web", "userrepoststimeline-missing-synthetic",
    "userrepoststimeline-error-synthetic",
    "blueverifiedfollowers-web", "blueverifiedfollowers-missing-synthetic",
    "blueverifiedfollowers-error-synthetic",
    "followersyouknow-web", "followersyouknow-missing-synthetic",
    "followersyouknow-error-synthetic",
    "aboutaccountquery-web", "aboutaccountquery-missing-synthetic",
    "aboutaccountquery-error-synthetic",
    "friends-following-list-web", "friends-following-list-missing-synthetic",
    "friends-following-list-error-synthetic",
    "friendships-update-web", "friendships-update-missing-synthetic",
    "friendships-update-error-synthetic",
  ])
  func enabledProfileFixturesExecuteTheirParser(_ name: String) async throws {
    let url = try #require(
      Bundle.module.url(
        forResource: name, withExtension: "json", subdirectory: "Fixtures/ProfileRelations"))
    let fixture = try JSONValue.parse(Data(contentsOf: url))
    let payload = try #require(fixture.at(["payload"]))
    let body = payload.at(["data"]) ?? payload
    let cid = try #require(fixture.at(["contractID"])?.stringValue)
    func parse() async throws {
      switch cid {
      case "RWEB-075", "RWEB-076", "RWEB-077":
        let query = QueryIdentity(
          account: AccountID(userID: "SYNTHETIC-owner"),
          timeline: cid == "RWEB-075" ? .userPosts : .userDirectory, owner: "SYNTHETIC-target",
          child: cid == "RWEB-075" ? "reposts" : cid == "RWEB-076" ? "verified" : "known")
        let profile = try NormalizationProfile(
          name: cid, version: 1, timelinePath: ["user", "result", "timeline", "timeline"],
          indexUnit: .unicodeScalar)
        let context = NormalizationContext(
          query: query, direction: .refresh, responseRevision: "SYNTHETIC")
        let result =
          cid == "RWEB-075"
          ? try await TimelineNormalizer.normalize(body, profile: profile, context: context)
          : try await UserDirectoryNormalizer.normalize(body, profile: profile, context: context)
        #expect(!result.patch.instructions.isEmpty)
        if cid == "RWEB-075" {
          #expect(
            result.entities.posts.contains { if case .value = $0.repost { true } else { false } })
        } else {
          #expect(!result.entities.users.isEmpty)
        }
      case "XGQL-437":
        let raw = body.at(["user_result_by_screen_name", "result"])
        let id = raw?.at(["rest_id"])?.stringValue ?? "SYNTHETIC-target"
        let name = raw?.at(["core", "screen_name"])?.stringValue ?? "SYNTHETIC-target"
        let result = try AccountAbout.decode(body, user: UserIdentity(userID: id), username: name)
        #expect(result.countryAccurate == true)
      case "X-REST-13":
        let result = try FollowingContextPage.decode(
          body, owner: AccountRef(id: AccountID(userID: "SYNTHETIC-owner"), sessionGeneration: 1),
          target: UserIdentity(userID: "SYNTHETIC-target"))
        #expect(result.totalCount == 1 && result.users.count == 1)
        #expect(result.nextCursor == nil)
      case "X-REST-12":
        let source =
          body.at(["relationship", "source", "id_str"])?.stringValue ?? "SYNTHETIC-owner"
        let target =
          body.at(["relationship", "target", "id_str"])?.stringValue ?? "SYNTHETIC-target"
        let result = try ProfileRelationship.decode(
          .array([body]), owner: AccountRef(id: AccountID(userID: source), sessionGeneration: 1),
          target: UserIdentity(userID: target))
        #expect(result.following == true && result.wantRetweets == true)
      default: Issue.record("Unexpected contract")
      }
    }
    if name.hasSuffix("web") {
      try await parse()
    } else {
      await #expect(throws: (any Error).self) { try await parse() }
    }
  }
}
