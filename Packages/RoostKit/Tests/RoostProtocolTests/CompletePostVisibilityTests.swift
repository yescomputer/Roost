import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import RoostText
import Testing

struct CompletePostVisibilityTests {
  @Test(arguments: [
    "XGQL-351/home-web", "XGQL-398/search-top-web", "XGQL-398/search-latest-web",
    "XGQL-440/detail-web", "RWEB-022/profile-public-web", "RWEB-023/profile-public-web",
    "RWEB-024/profile-public-web", "ProfileRelations/userrepoststimeline-web",
  ])
  func capturedCompleteObjectsStateVisibilityWithoutExecutionLookups(_ fixture: String)
    async throws
  {
    let parts = fixture.split(separator: "/").map(String.init)
    let url = try #require(
      Bundle.module.url(
        forResource: parts[1], withExtension: "json", subdirectory: "Fixtures/" + parts[0]))
    let raw = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
    let query = QueryIdentity(account: AccountID(userID: "SYNTHETIC-viewer"), timeline: .home)
    let profile = try NormalizationProfile(
      name: "SYNTHETIC-full-visibility", version: 1, timelinePath: ["timeline"],
      indexUnit: .unicodeScalar)
    var complete = 0
    for tweet in tweets(raw) {
      let payload: JSONValue = .object([
        "timeline": .object([
          "instructions": .array([
            .object([
              "type": .string("TimelineAddEntries"),
              "entries": .array([
                .object([
                  "entryId": .string("SYNTHETIC-entry"), "sortIndex": .string("1"),
                  "content": .object([
                    "entryType": .string("TimelineTimelineItem"),
                    "itemContent": .object([
                      "itemType": .string("TimelineTweet"),
                      "tweet_results": .object(["result": tweet]),
                    ]),
                  ]),
                ])
              ]),
            ])
          ])
        ])
      ])
      let batch = try await TimelineNormalizer.normalize(
        payload, profile: profile,
        context: NormalizationContext(
          query: query, direction: .refresh, responseRevision: "SYNTHETIC"))
      for post in batch.entities.posts {
        guard case .value = post.author, case .value = post.content else { continue }
        complete += 1
        #expect(
          batch.entities.postViewers.contains {
            $0.post == post.id && $0.visibility == .value(.visible)
          })
      }
    }
    #expect(complete > 0)
  }
  private func tweets(_ value: JSONValue) -> [JSONValue] {
    switch value {
    case .object(let fields):
      return (fields["__typename"]?.stringValue == "Tweet" ? [value] : [])
        + fields.values.flatMap(tweets)
    case .array(let values): return values.flatMap(tweets)
    default: return []
    }
  }
}
