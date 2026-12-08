import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import RoostText
import Testing

struct SniffedTimelineNormalizerTests {
  @Test func discoversNestedURTInstructionsStripsPromotedEntriesAndExtractsCursors() async throws {
    let postItem: JSONValue = .object([
      "entryId": .string("tweet-9001"),
      "sortIndex": .string("100"),
      "content": .object([
        "__typename": .string("TimelineTimelineItem"),
        "itemContent": .object([
          "__typename": .string("TimelineTweet"),
          "tweet_results": .object([
            "result": .object([
              "__typename": .string("Tweet"),
              "rest_id": .string("9001"),
              "core": .object([
                "user_results": .object([
                  "result": .object([
                    "__typename": .string("User"),
                    "rest_id": .string("42"),
                    "core": .object([
                      "name": .string("Ada"),
                      "screen_name": .string("ada"),
                    ]),
                  ])
                ])
              ]),
              "legacy": .object([
                "id_str": .string("9001"),
                "user_id_str": .string("42"),
                "created_at": .string("Wed Oct 10 20:19:24 +0000 2018"),
                "full_text": .string("Custom sniffed feed post"),
              ]),
            ])
          ]),
        ]),
      ]),
    ])
    let promotedItem: JSONValue = .object([
      "entryId": .string("promoted-tweet-1"),
      "sortIndex": .string("99"),
      "content": .object([
        "__typename": .string("TimelineTimelineItem"),
        "itemContent": .object([
          "__typename": .string("TimelineTweet"),
          "promotedMetadata": .object(["impressionId": .string("ad-1")]),
        ]),
      ]),
    ])
    let cursorItem: JSONValue = .object([
      "entryId": .string("cursor-bottom-0"),
      "sortIndex": .string("1"),
      "content": .object([
        "__typename": .string("TimelineTimelineCursor"),
        "cursorType": .string("Bottom"),
        "value": .string("NEXT-PAGE-CURSOR"),
      ]),
    ])
    let response: JSONValue = .object([
      "custom_root": .object([
        "nested_feed": .object([
          "timeline": .object([
            "instructions": .array([
              .object([
                "type": .string("TimelineAddEntries"),
                "entries": .array([postItem, promotedItem, cursorItem]),
              ])
            ])
          ])
        ])
      ])
    ])

    #expect(
      SniffedTimelineNormalizer.discoverTimelinePath(in: response) == [
        "custom_root", "nested_feed", "timeline",
      ])

    let profile = try NormalizationProfile(
      name: "custom.SearchTimeline", version: 1, timelinePath: [], indexUnit: .unicodeScalar)
    let context = NormalizationContext(
      query: QueryIdentity(account: AccountID(userID: "1"), timeline: .custom, owner: "s1"),
      direction: .refresh, responseRevision: "rev-1")
    let batch = try await TimelineResponseShape.discoveredURT.normalize(
      response, profile: profile, context: context)

    #expect(batch.entities.posts.map(\.id.postID) == ["9001"])
    #expect(batch.patch.cursors[.bottom] == .value(TimelineCursor(token: "NEXT-PAGE-CURSOR")))
  }

  @Test func rejectsNonURTPayloadsOrExcessiveNesting() async throws {
    let nonURT: JSONValue = .object([
      "viewer": .object(["settings": .object(["flag": .bool(true)])])
    ])
    #expect(SniffedTimelineNormalizer.discoverTimelinePath(in: nonURT) == nil)

    let profile = try NormalizationProfile(
      name: "custom.Lookup", version: 1, timelinePath: [], indexUnit: .unicodeScalar)
    let context = NormalizationContext(
      query: QueryIdentity(account: AccountID(userID: "1"), timeline: .custom, owner: "s1"),
      direction: .refresh, responseRevision: "rev-1")
    await #expect(throws: NormalizationError.missingTimeline) {
      _ = try await TimelineResponseShape.discoveredURT.normalize(
        nonURT, profile: profile, context: context)
    }

    // Wrap instructions deeper than maximumSearchDepth (10).
    var deep: JSONValue = .object(["instructions": .array([])])
    for index in 0..<12 {
      deep = .object(["level_\(index)": deep])
    }
    #expect(SniffedTimelineNormalizer.discoverTimelinePath(in: deep) == nil)
  }
}
