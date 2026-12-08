import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import RoostText
import Testing

/// Discovery payloads cannot expose promotion or opaque external widget links.
struct DiscoveryBoundaryTests {
  @Test(arguments: ["promoted", "frame", "unknown-grok", "tile-grok"])
  func discoveryNeverDisplaysPromotionOrExposesOpaqueWidgetLinks(_ variant: String) async throws {
    var item: [String: JSONValue] = [
      "itemType": .string("SYNTHETICFutureWidget"),
      "url": .object(["url": .string("https://grok.com/")]),
    ]
    if variant == "frame" {
      item["itemType"] = .string("TimelineFrame")
      item["payload"] = .string("SYNTHETIC <script>opaque</script>")
    }
    if variant == "tile-grok" {
      item["itemType"] = .string("TimelineTile")
      item["content"] = .object([
        "contentType": .string("TimelineTileContentStandard"), "title": .string("SYNTHETIC widget"),
      ])
    }
    var entry: [String: JSONValue] = [
      "entryId": .string("SYNTHETIC-entry"), "sortIndex": .string("1"),
      "content": .object([
        "entryType": .string("TimelineTimelineItem"), "itemContent": .object(item),
      ]),
    ]
    if variant == "promoted" { entry["promotedMetadata"] = .object([:]) }
    let instructions: JSONValue = .array([
      .object(["type": .string("TimelineAddEntries"), "entries": .array([.object(entry)])])
    ])
    let wire: JSONValue = .object(["timeline": .object(["instructions": instructions])])
    let batch = try await TimelineNormalizer.normalize(
      wire,
      profile: NormalizationProfile(
        name: "SYNTHETIC", version: 1, timelinePath: ["timeline"], indexUnit: .unicodeScalar),
      context: NormalizationContext(
        query: QueryIdentity(account: AccountID(userID: "SYNTHETIC"), timeline: .explore),
        direction: .refresh, responseRevision: "SYNTHETIC"))
    let entries = batch.patch.instructions.flatMap { instruction -> [TimelineEntry] in
      if case .add(let entries) = instruction { return entries }
      return []
    }
    if variant == "promoted" {
      #expect(entries.isEmpty)
    } else if variant == "tile-grok" {
      #expect(entries.first?.content == .item(.tile(title: "SYNTHETIC widget", link: nil)))
    } else {
      let type = variant == "frame" ? "TimelineFrame" : "SYNTHETICFutureWidget"
      #expect(entries.first?.content == .item(.unknown(rawType: type, link: nil)))
    }
  }
}
