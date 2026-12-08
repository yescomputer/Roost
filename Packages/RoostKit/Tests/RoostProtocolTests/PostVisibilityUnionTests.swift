import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import RoostText
import Testing

/// Uses only the pre-CE19 normalizer API; this same source compiles against the frozen helper.
struct PostVisibilityUnionTests {
  @Test(arguments: [false, true])
  func unavailableAndReadableCopiesNeverDependOnResponseOrder(_ reversed: Bool) async throws {
    let plain: JSONValue = .object([
      "__typename": .string("Tweet"), "rest_id": .string("SYNTHETIC-shared"),
      "core": .object([
        "user_results": .object([
          "result": .object(["__typename": .string("User"), "rest_id": .string("SYNTHETIC-author")])
        ])
      ]),
      "legacy": .object([
        "full_text": .string("SYNTHETIC body"), "id_str": .string("SYNTHETIC-shared"),
      ]),
    ])
    let hidden: JSONValue = .object([
      "__typename": .string("TweetUnavailable"), "rest_id": .string("SYNTHETIC-shared"),
      "message": .string("SYNTHETIC hidden"),
    ])
    let values = reversed ? [plain, hidden] : [hidden, plain]
    let entries: [JSONValue] = values.enumerated().map { index, value in
      .object([
        "entryId": .string("SYNTHETIC-\(index)"), "sortIndex": .string(String(10 - index)),
        "content": .object([
          "entryType": .string("TimelineTimelineItem"),
          "itemContent": .object([
            "itemType": .string("TimelineTweet"), "tweet_results": .object(["result": value]),
          ]),
        ]),
      ])
    }
    let wire: JSONValue = .object([
      "timeline": .object([
        "instructions": .array([
          .object(["type": .string("TimelineAddEntries"), "entries": .array(entries)])
        ])
      ])
    ])
    let batch = try await TimelineNormalizer.normalize(
      wire,
      profile: NormalizationProfile(
        name: "SYNTHETIC", version: 1, timelinePath: ["timeline"], indexUnit: .unicodeScalar),
      context: NormalizationContext(
        query: QueryIdentity(account: AccountID(userID: "SYNTHETIC-owner"), timeline: .home),
        direction: .refresh, responseRevision: "SYNTHETIC"))
    #expect(batch.entities.postViewers.count == 2)
    #expect(
      batch.entities.postViewers.allSatisfy {
        $0.visibility == .value(.unavailable("SYNTHETIC hidden"))
      })
  }
}
