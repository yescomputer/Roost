import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import Testing

struct ExploreDirectoryTests {
  @Test func initialInlinePageUsesLogicalIDToResolveDirectoryTarget() throws {
    let first: JSONValue = .object([
      "id": .string("SYNTHETIC-new-first"), "labelText": .string("SYNTHETIC first"),
      "timeline": .object(["id": .string("SYNTHETIC opaque +/=")]),
    ])
    let initial: JSONValue = .object([
      "id": .string("SYNTHETIC-new-first"), "labelText": .string("Explore"),
      "timeline": .object(["timeline": .object(["instructions": .array([])])]),
    ])
    let root: JSONValue = .object([
      "explore_page": .object([
        "body": .object([
          "__typename": .string("SegmentedTimelines"), "initialTimeline": initial,
          "timelines": .array([first]),
        ])
      ])
    ])
    let result = try ExploreOverview.decode(root)
    #expect(result.initialID == "SYNTHETIC-new-first")
    #expect(result.segments.first?.timelineID == "SYNTHETIC opaque +/=")
    #expect(result.segments.first?.label == "SYNTHETIC first")
  }
}
