import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import RoostText
import Testing

struct ExploreNormalizationMatrixTests {
  enum Parser: String, CaseIterable, Sendable {
    case segments, trend, frame, userModule, story, settings, locations, connect, feedbackMenu
  }
  enum Shape: String, CaseIterable, Sendable {
    case valid, empty, missing, null, wrongType, duplicate, businessError, partial, unknownEnum,
      truncated
  }
  func fixture(_ name: String) throws -> JSONValue {
    let url = try #require(
      Bundle.module.url(
        forResource: name + "-synthetic", withExtension: "json", subdirectory: "Fixtures/Explore"))
    return try #require(try JSONValue.parse(Data(contentsOf: url)).at(["payload"]))
  }
  func timeline(_ entries: [JSONValue], actions: [JSONValue] = []) -> JSONValue {
    .object([
      "data": .object([
        "timeline": .object([
          "timeline": .object([
            "instructions": .array([
              .object(["type": .string("TimelineAddEntries"), "entries": .array(entries)])
            ]),
            "responseObjects": .object(["feedbackActions": .array(actions)]),
          ])
        ])
      ])
    ])
  }
  func entry(_ value: JSONValue, id: String = "SYNTHETIC-item") -> JSONValue {
    .object([
      "entryId": .string(id), "sortIndex": .string("10"),
      "content": .object([
        "entryType": .string("TimelineTimelineItem"), "itemContent": value,
      ]),
    ])
  }
  func normalize(_ root: JSONValue) async throws -> NormalizedBatch {
    try ExploreWire.object(root)
    return try await ExploreNormalization.timeline(
      root.at(["data"]) ?? root,
      profile: NormalizationProfile(
        name: "SYNTHETIC", version: 1, timelinePath: ["timeline", "timeline"],
        indexUnit: .unicodeScalar),
      context: NormalizationContext(
        query: QueryIdentity(account: AccountID(userID: "SYNTHETIC"), timeline: .exploreSegment),
        direction: .refresh, responseRevision: "SYNTHETIC"))
  }
  func entries(_ batch: NormalizedBatch) -> [TimelineEntry] {
    batch.patch.instructions.flatMap { instruction -> [TimelineEntry] in
      if case .add(let entries) = instruction { return entries }
      return []
    }
  }
  @Test(arguments: Parser.allCases, Shape.allCases)
  func parserShapeMatrixUsesProductionDecoders(_ parser: Parser, _ shape: Shape) async throws {
    if shape == .truncated {
      // Truncated JSON is rejected before every endpoint's production decoder.
      #expect(throws: (any Error).self) { try JSONValue.parse(Data(#"{"data":["#.utf8)) }
      return
    }
    let nonObject: JSONValue = shape == .null ? .null : .array([.string("SYNTHETIC wrong type")])
    switch parser {
    case .settings:
      var root = try fixture("explore-settings-success")
      if shape == .empty || shape == .missing { root = .object([:]) }
      if shape == .null || shape == .wrongType { root = nonObject }
      if shape == .partial {
        var fields = try #require(root.objectValue)
        fields["places"] = nil
        root = .object(fields)
      }
      if shape == .businessError {
        var fields = try #require(root.objectValue)
        fields["errors"] = .array([.object(["code": .integer(186)])])
        root = .object(fields)
      }
      if shape == .unknownEnum {
        var fields = try #require(root.objectValue)
        fields["use_current_location"] = .string("SYNTHETIC unknown")
        root = .object(fields)
      }
      if [.valid, .duplicate].contains(shape) {
        #expect(try ExploreSettings.decode(root).places.isEmpty)
      } else {
        #expect(throws: (any Error).self) { try ExploreSettings.decode(root) }
      }
    case .locations:
      var root = try fixture("explorelocations-success")
      if shape == .empty { root = .array([]) }
      if shape == .missing || shape == .businessError {
        root = .object(["errors": .array([.object(["code": .integer(186)])])])
      }
      if shape == .null || shape == .wrongType { root = nonObject }
      if shape == .partial { root = .array([.object(["place_id": .string("SYNTHETIC-only-id")])]) }
      if shape == .duplicate {
        root = .array(try #require(root.arrayValue) + #require(root.arrayValue))
      }
      if shape == .unknownEnum {
        var fields = try #require(root.arrayValue?.first?.objectValue)
        fields["location_type"] = .string("SYNTHETIC-future-type")
        root = .array([.object(fields)])
      }
      if [.valid, .empty, .duplicate, .unknownEnum].contains(shape) {
        #expect(try ExploreLocation.decode(root).count == (shape == .empty ? 0 : 1))
      } else {
        #expect(throws: (any Error).self) { try ExploreLocation.decode(root) }
      }
    case .segments:
      let original = try fixture("explorepage-success")
      var body = try #require(original.at(["data", "explore_page", "body"])?.objectValue)
      switch shape {
      case .empty: body["timelines"] = .array([])
      case .missing, .partial: body["initialTimeline"] = nil
      case .null: body["timelines"] = .null
      case .wrongType: body["timelines"] = .bool(true)
      case .duplicate:
        body["timelines"] = .array([
          try #require(body["initialTimeline"]), try #require(body["initialTimeline"]),
        ])
      case .unknownEnum: body["__typename"] = .string("SYNTHETIC-future-body")
      default: break
      }
      var root: JSONValue = .object([
        "data": .object(["explore_page": .object(["body": .object(body)])])
      ])
      if shape == .businessError {
        root = .object([
          "errors": .array([.object(["code": .integer(186)])]),
          "data": try #require(root.at(["data"])),
        ])
      }
      if shape == .valid {
        #expect(
          try ExploreOverview.decode(shape == .businessError ? root : (root.at(["data"]) ?? root))
            .segments.count == 2)
      } else {
        #expect(throws: (any Error).self) {
          try ExploreOverview.decode(shape == .businessError ? root : (root.at(["data"]) ?? root))
        }
      }
    case .story:
      var story = try #require(
        try fixture("aitrendbyrestid-success").at(["data", "ai_trend_by_rest_id", "result"])?
          .objectValue)
      if shape == .empty { story["page"] = .object(["post_timelines": .array([])]) }
      if shape == .missing || shape == .partial { story["rest_id"] = nil }
      if shape == .unknownEnum { story["__typename"] = .string("SYNTHETIC-future-story") }
      if shape == .duplicate, var page = story["page"]?.objectValue,
        let rows = page["post_timelines"]?.arrayValue
      {
        page["post_timelines"] = .array(rows + rows)
        story["page"] = .object(page)
      }
      var result: JSONValue = .object(story)
      if shape == .null || shape == .wrongType { result = nonObject }
      var root: JSONValue = .object([
        "data": .object(["ai_trend_by_rest_id": .object(["result": result])])
      ])
      if shape == .businessError {
        root = .object([
          "errors": .array([.object(["code": .integer(186)])]),
          "data": try #require(root.at(["data"])),
        ])
      }
      if [.valid, .empty, .unknownEnum].contains(shape) {
        #expect(
          try ExploreStory.decode(
            shape == .businessError ? root : (root.at(["data"]) ?? root), id: "SYNTHETIC-story"
          ).id == "SYNTHETIC-story")
      } else {
        #expect(throws: (any Error).self) {
          try ExploreStory.decode(
            shape == .businessError ? root : (root.at(["data"]) ?? root), id: "SYNTHETIC-story")
        }
      }
    case .trend:
      var value: JSONValue = .object([
        "itemType": .string("TimelineTrend"), "name": .string("SYNTHETIC Maple"),
      ])
      if shape == .empty { value = .object(["name": .string("")]) }
      if shape == .missing || shape == .partial {
        value = .object(["itemType": .string("TimelineTrend")])
      }
      if shape == .null || shape == .wrongType { value = nonObject }
      if shape == .businessError {
        value = .object(["errors": .array([.object(["code": .integer(186)])])])
      }
      if shape == .unknownEnum {
        value = .object([
          "name": .string("SYNTHETIC Maple"),
          "trend_url": .object(["url": .string("https://grok.com/")]),
        ])
      }
      if [.valid, .duplicate, .unknownEnum].contains(shape) {
        #expect(try ExploreTrend.decode(value, info: nil, actions: nil).name == "SYNTHETIC Maple")
      } else {
        #expect(throws: (any Error).self) {
          try ExploreTrend.decode(value, info: nil, actions: nil)
        }
      }
    case .frame:
      var payload: JSONValue = .string(
        "SYNTHETIC opaque! not-base64 <script>https://grok.com</script>")
      if shape == .empty { payload = .string("") }
      if shape == .null { payload = .null }
      if shape == .wrongType { payload = .object(["arbitrary": .string("SYNTHETIC")]) }
      var frame: [String: JSONValue] = ["itemType": .string("TimelineFrame"), "payload": payload]
      if shape == .missing || shape == .partial { frame["payload"] = nil }
      let batch = try await normalize(timeline([entry(.object(frame))]))
      let first = try #require(entries(batch).first)
      #expect(first.content == .item(.unknown(rawType: "TimelineFrame", link: nil)))
      #expect(batch.entities.posts.isEmpty && batch.entities.users.isEmpty)
    case .userModule, .connect:
      var root = try fixture("connecttabtimeline-success")
      if shape == .empty {
        root = .object([
          "data": .object([
            "connect_tab_timeline": .object(["timeline": .object(["instructions": .array([])])])
          ])
        ])
      }
      if [.missing, .partial].contains(shape) { root = .object([:]) }
      if [.null, .wrongType].contains(shape) { root = nonObject }
      if shape == .businessError {
        root = .object([
          "errors": .array([.object(["code": .integer(186)])]),
          "data": try #require(root.at(["data"])),
        ])
      }
      let profile = try NormalizationProfile(
        name: "SYNTHETIC", version: 1, timelinePath: ["connect_tab_timeline", "timeline"],
        indexUnit: .unicodeScalar)
      let context = NormalizationContext(
        query: QueryIdentity(account: AccountID(userID: "SYNTHETIC"), timeline: .connectPeople),
        direction: .refresh, responseRevision: "SYNTHETIC")
      if [.valid, .empty, .duplicate, .unknownEnum].contains(shape) {
        let batch = try await ExploreNormalization.timeline(
          shape == .businessError ? root : (root.at(["data"]) ?? root), profile: profile,
          context: context)
        #expect(entries(batch).isEmpty == (shape == .empty))
      } else {
        await #expect(throws: (any Error).self) {
          try await ExploreNormalization.timeline(
            shape == .businessError ? root : (root.at(["data"]) ?? root), profile: profile,
            context: context)
        }
      }
    case .feedbackMenu:
      let key: JSONValue = .string("SYNTHETIC-key")
      var info: JSONValue = .object([
        "feedbackKeys": .array([key]), "feedbackMetadata": .string("SYNTHETIC metadata"),
      ])
      var action: [String: JSONValue] = [
        "feedbackType": .string("SeeFewer"),
        "feedbackUrl": .string("/2/guide/insert_feedback/trend_spam_feedback_key.json"),
        "prompt": .string("SYNTHETIC prompt"), "confirmation": .string("SYNTHETIC confirmation"),
      ]
      if [.empty, .missing, .partial].contains(shape) { info = .object([:]) }
      if shape == .null || shape == .wrongType { info = nonObject }
      if shape == .unknownEnum {
        action["feedbackUrl"] = .string("/2/guide/insert_feedback/SYNTHETIC-unknown.json")
      }
      if shape == .businessError { action["feedbackType"] = .string("Dismiss") }
      let row: JSONValue = .object(["key": key, "value": .object(action)])
      let result = TrendFeedbackMenu.decode(
        info: info, actions: .array(shape == .duplicate ? [row, row] : [row]))
      #expect((result != nil) == (shape == .valid))
    }
  }

  @Test(
    arguments: ["trend-spotlight", "trend", "tweet", "user", "module", "frame", "unknown-promoted"]
      .flatMap { k in ["only", "mixed-first", "mixed-last"].map { (k, $0) } },
    ["self", "entry-wrapper", "module-parent", "nested-child", "conflicting-partial"])
  func allPromotedMarkersAreFilteredBeforeRowsAndFrames(_ input: (String, String), _ marker: String)
    async throws
  {
    let (kind, position) = input
    let types = [
      "trend-spotlight": "TimelineEventSummary", "trend": "TimelineTrend", "tweet": "TimelineTweet",
      "user": "TimelineUser", "frame": "TimelineFrame", "unknown-promoted": "SYNTHETICFutureType",
    ]
    var item: [String: JSONValue] = [
      "itemType": .string(types[kind] ?? "TimelineLabel"), "name": .string("SYNTHETIC-ad"),
      "payload": .string("SYNTHETIC opaque"),
    ]
    var ad = entry(.object(item), id: "SYNTHETIC-ad")
    switch marker {
    case "self":
      item["promoted_metadata"] = .object([:])
      ad = entry(.object(item), id: "SYNTHETIC-ad")
    case "entry-wrapper", "conflicting-partial":
      var object = try #require(ad.objectValue)
      object["promotedMetadata"] =
        marker == "entry-wrapper" ? .object([:]) : .string("SYNTHETIC partial marker")
      ad = .object(object)
    case "nested-child":
      item["nested"] = .object(["advertiser_results": .object([:])])
      ad = entry(.object(item), id: "SYNTHETIC-ad")
    default:
      ad = .object([
        "entryId": .string("SYNTHETIC-ad"), "sortIndex": .string("9"),
        "content": .object([
          "entryType": .string("TimelineTimelineModule"), "promotedMetadata": .object([:]),
          "items": .array([
            .object([
              "entryId": .string("SYNTHETIC-child"),
              "item": .object(["itemContent": .object(item)]),
            ])
          ]),
        ]),
      ])
    }
    if kind == "module", marker != "module-parent" {
      var object = try #require(ad.objectValue)
      var content = try #require(object["content"]?.objectValue)
      content["entryType"] = .string("TimelineTimelineModule")
      content["items"] = .array([
        .object(["entryId": .string("SYNTHETIC-child"), "item": .object(content)])
      ])
      object["content"] = .object(content)
      ad = .object(object)
    }
    let ordinary = entry(
      .object(["itemType": .string("TimelineLabel"), "text": .string("SYNTHETIC ordinary")]),
      id: "SYNTHETIC-ordinary")
    let input =
      position == "only" ? [ad] : position == "mixed-first" ? [ad, ordinary] : [ordinary, ad]
    let batch = try await normalize(timeline(input))
    #expect(entries(batch).map(\.id.entryID) == (position == "only" ? [] : ["SYNTHETIC-ordinary"]))
    #expect(batch.entities.posts.isEmpty && batch.entities.users.isEmpty)
  }
  /// The edited settings (places and the two toggles) must be read; the story and trend-format
  /// flags are not edited here and read as off when absent.
  @Test(
    arguments: [
      "is_stories_available", "is_unified_trends", "places", "use_current_location",
      "use_fun_mode_stories", "use_personalized_trends",
    ], ["missing", "null", "wrong-type"])
  func onlyEditedExploreSettingsAreRequired(_ key: String, _ fault: String) throws {
    var fields = try #require(try fixture("explore-settings-success").objectValue)
    fields[key] = fault == "missing" ? nil : fault == "null" ? .null : .string("SYNTHETIC invalid")
    if ["is_stories_available", "is_unified_trends", "use_fun_mode_stories"].contains(key) {
      let settings = try ExploreSettings.decode(.object(fields))
      #expect(
        !settings.isStoriesAvailable || key != "is_stories_available")
      #expect(!settings.isUnifiedTrends || key != "is_unified_trends")
      #expect(!settings.useFunModeStories || key != "use_fun_mode_stories")
    } else {
      #expect(throws: (any Error).self) { try ExploreSettings.decode(.object(fields)) }
    }
  }
}
