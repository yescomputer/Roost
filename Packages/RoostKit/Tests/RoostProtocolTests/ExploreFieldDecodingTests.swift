import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import Testing

/// Every mutation starts from a named, valid synthetic fixture and crosses the real decoder.
/// Required fields reject the response; absent optional material cannot create an action.
struct ExploreFieldDecodingTests {
  enum Mutation: String, CaseIterable, Sendable {
    case missing, null, wrongType
    var replacement: JSONValue? {
      switch self {
      case .missing: nil
      case .null: .null
      case .wrongType: .bool(true)
      }
    }
  }
  private func replacing(_ value: JSONValue, path: ArraySlice<String>, with new: JSONValue?) throws
    -> JSONValue
  {
    let key = try #require(path.first)
    if var rows = value.arrayValue, let index = Int(key), rows.indices.contains(index) {
      if path.count == 1 {
        rows[index] = try #require(new)
      } else {
        rows[index] = try replacing(rows[index], path: path.dropFirst(), with: new)
      }
      return .array(rows)
    }
    var object = try #require(value.objectValue)
    if path.count == 1 {
      object[key] = new
    } else {
      object[key] = try replacing(try #require(object[key]), path: path.dropFirst(), with: new)
    }
    return .object(object)
  }
  private func mutate(_ value: JSONValue, _ path: String, _ mutation: Mutation) throws -> JSONValue
  {
    try replacing(
      value, path: path.split(separator: "/").map(String.init)[...], with: mutation.replacement)
  }
  private func fixture(_ name: String) throws -> JSONValue {
    try ExploreNormalizationMatrixTests().fixture(name).at(["data"])
      ?? ExploreNormalizationMatrixTests().fixture(name)
  }
  @Test(
    arguments: [
      "explore_page", "explore_page/body", "explore_page/body/__typename",
      "explore_page/body/initialTimeline", "explore_page/body/initialTimeline/id",
      "explore_page/body/timelines", "explore_page/body/timelines/0/id",
      "explore_page/body/timelines/0/labelText", "explore_page/body/timelines/0/timeline",
      "explore_page/body/timelines/0/timeline/id",
    ], Mutation.allCases)
  func requiredDirectoryFieldsNeverProduceASelectableDescriptor(
    _ path: String, _ mutation: Mutation
  )
    throws
  {
    let original = try fixture("explorepage-success")
    #expect(try ExploreOverview.decode(original).segments.count == 2)
    let changed = try mutate(original, path, mutation)
    #expect(throws: (any Error).self) { try ExploreOverview.decode(changed) }
  }
  @Test(arguments: Mutation.allCases)
  func optionalDirectoryRefreshIntervalDoesNotInventAnInterval(_ mutation: Mutation) throws {
    let changed = try mutate(
      fixture("explorepage-success"), "explore_page/body/timelines/0/refreshIntervalSec", mutation)
    let value = try ExploreOverview.decode(changed)
    #expect(value.segments.first?.refreshInterval == nil)
    #expect(value.segments.first?.timelineID == "SYNTHETIC-timeline-one")
  }
  @Test(
    arguments: [
      "ai_trend_by_rest_id", "ai_trend_by_rest_id/result", "ai_trend_by_rest_id/result/rest_id",
      "ai_trend_by_rest_id/result/page", "ai_trend_by_rest_id/result/page/post_timelines",
      "ai_trend_by_rest_id/result/page/post_timelines/0/label",
      "ai_trend_by_rest_id/result/page/post_timelines/0/post_timeline",
      "ai_trend_by_rest_id/result/page/post_timelines/0/post_timeline/id",
    ], Mutation.allCases)
  func requiredStoryFieldsNeverInventATimeline(_ path: String, _ mutation: Mutation) throws {
    let original = try fixture("aitrendbyrestid-success")
    #expect(try ExploreStory.decode(original, id: "SYNTHETIC-story").timelines.count == 2)
    let changed = try mutate(original, path, mutation)
    #expect(throws: (any Error).self) {
      try ExploreStory.decode(changed, id: "SYNTHETIC-story")
    }
  }
  @Test(arguments: ["title", "summary", "disclaimer", "topics"], Mutation.allCases)
  func optionalStoryFieldsRemainReadOnlyOrRejectInvalidTopics(_ field: String, _ mutation: Mutation)
    throws
  {
    let paths = [
      "title": "page/article/title", "summary": "page/article/article_text/text",
      "disclaimer": "page/disclaimer", "topics": "contexts/topics",
    ]
    let changed = try mutate(
      fixture("aitrendbyrestid-success"),
      "ai_trend_by_rest_id/result/" + #require(paths[field]), mutation)
    if field == "topics", mutation == .wrongType {
      #expect(throws: (any Error).self) {
        try ExploreStory.decode(changed, id: "SYNTHETIC-story")
      }
      return
    }
    let value = try ExploreStory.decode(changed, id: "SYNTHETIC-story")
    #expect(value.timelines.map(\.timelineID) == ["SYNTHETIC-top", "SYNTHETIC-latest"])
    if field == "title" { #expect(value.title == nil) }
    if field == "summary" { #expect(value.summary == nil) }
    if field == "disclaimer" { #expect(value.disclaimer == nil) }
    if field == "topics" { #expect(value.topics.isEmpty) }
  }
  @Test(
    arguments: [
      "name", "trend_url/url", "trend_metadata/domain_context", "trend_metadata/meta_description",
    ], Mutation.allCases)
  func eachTrendFieldControlsOnlyItsSupportedMaterial(_ field: String, _ mutation: Mutation) throws
  {
    let trend: JSONValue = .object([
      "name": .string("SYNTHETIC trend"),
      "trend_url": .object(["url": .string("twitter://trending/SYNTHETIC-story")]),
      "trend_metadata": .object([
        "domain_context": .string("SYNTHETIC context"),
        "meta_description": .string("SYNTHETIC count"),
      ]),
    ])
    #expect(
      try ExploreTrend.decode(trend, info: nil, actions: nil).target == .story("SYNTHETIC-story"))
    let changed = try mutate(trend, field, mutation)
    if field == "name" {
      #expect(throws: (any Error).self) {
        try ExploreTrend.decode(changed, info: nil, actions: nil)
      }
      return
    }
    let value = try ExploreTrend.decode(changed, info: nil, actions: nil)
    #expect(value.name == "SYNTHETIC trend" && value.feedback == nil)
    if field == "trend_url/url" { #expect(value.target == nil) }
    if field == "trend_metadata/domain_context" { #expect(value.context == nil) }
    if field == "trend_metadata/meta_description" { #expect(value.postCount == nil) }
  }
  @Test(arguments: ["place_id", "name", "location_type"], Mutation.allCases)
  func locationIdentityIsRequiredButItsKindOnlyLabels(_ field: String, _ mutation: Mutation)
    throws
  {
    let original = try fixture("explorelocations-success")
    #expect(try ExploreLocation.decode(original).count == 1)
    let changed = try mutate(original, "0/" + field, mutation)
    if field == "location_type" {
      #expect(try ExploreLocation.decode(changed).first?.type == "")
    } else {
      #expect(throws: (any Error).self) { try ExploreLocation.decode(changed) }
    }
  }
  @Test(
    arguments: [
      "info/feedbackKeys", "info/feedbackMetadata", "actions/0/key", "actions/0/value/feedbackType",
      "actions/0/value/feedbackUrl", "actions/0/value/prompt", "actions/0/value/confirmation",
    ], Mutation.allCases)
  func eachFeedbackMenuFieldMustBePresentBeforeAnActionExists(_ field: String, _ mutation: Mutation)
    throws
  {
    let original: JSONValue = .object([
      "info": .object([
        "feedbackKeys": .array([.string("SYNTHETIC-key")]),
        "feedbackMetadata": .string("SYNTHETIC metadata"),
      ]),
      "actions": .array([
        .object([
          "key": .string("SYNTHETIC-key"),
          "value": .object([
            "feedbackType": .string("SeeFewer"),
            "feedbackUrl": .string("/2/guide/insert_feedback/trend_spam_feedback_key.json"),
            "prompt": .string("SYNTHETIC prompt"),
            "confirmation": .string("SYNTHETIC confirmation"),
          ]),
        ])
      ]),
    ])
    #expect(
      TrendFeedbackMenu.decode(info: original.at(["info"]), actions: original.at(["actions"]))
        != nil)
    let changed = try mutate(original, field, mutation)
    #expect(
      TrendFeedbackMenu.decode(info: changed.at(["info"]), actions: changed.at(["actions"])) == nil)
  }
}
