public import RoostDomain
public import RoostIdentity

extension ExploreOverview {
  public static func decode(_ data: JSONValue) throws -> Self {
    try ExploreWire.object(data)
    guard let body = data.at(["explore_page", "body"]),
      body.at(["__typename"])?.stringValue == "SegmentedTimelines",
      let raw = body.at(["timelines"])?.arrayValue, !raw.isEmpty, raw.count <= 32,
      let initial = body.at(["initialTimeline"])
    else { throw ExploreError.incomplete }
    func segment(_ value: JSONValue) throws -> ExploreSegment {
      guard let id = value.at(["id"])?.stringValue, ExploreWire.identifier(id),
        let label = value.at(["labelText"])?.stringValue, !label.isEmpty, label.utf8.count <= 4096,
        let timelineID = value.at(["timeline", "id"])?.stringValue,
        ExploreWire.identifier(timelineID)
      else { throw ExploreError.incomplete }
      let seconds = value.at(["refreshIntervalSec"])?.integerValue.flatMap(Int.init(exactly:))
      return ExploreSegment(
        id: id, label: label, timelineID: timelineID,
        refreshInterval: seconds.flatMap { (1...604_800).contains($0) ? $0 : nil })
    }
    let segments = try raw.map(segment)
    // The inline initial page has no GraphQL timeline ID on the official web response.
    // Its logical ID selects the descriptor that does contain the opaque request target.
    guard initial.objectValue != nil, let initialID = initial.at(["id"])?.stringValue,
      let first = segments.first(where: { $0.id == initialID })
    else { throw ExploreError.incomplete }
    if let supplied = initial.at(["timeline", "id"]) {
      guard supplied.stringValue == first.timelineID else { throw ExploreError.conflict }
    }
    guard Set(segments.map(\.id)).count == segments.count,
      Set(segments.map(\.timelineID)).count == segments.count,
      segments.contains(where: { $0.id == first.id && $0.timelineID == first.timelineID })
    else { throw ExploreError.conflict }
    return Self(initialID: first.id, segments: segments)
  }
}

extension ExploreStory {
  public static func decode(_ data: JSONValue, id: String) throws -> Self {
    try ExploreWire.object(data)
    guard ExploreWire.identifier(id), let result = data.at(["ai_trend_by_rest_id", "result"]),
      result.at(["rest_id"])?.stringValue == id, let page = result.at(["page"]),
      page.objectValue != nil,
      let raw = page.at(["post_timelines"])?.arrayValue, raw.count <= 32
    else { throw ExploreError.incomplete }
    let timelines = try raw.map { row in
      guard let label = row.at(["label"])?.stringValue, !label.isEmpty,
        let timeline = row.at(["post_timeline", "id"])?.stringValue,
        ExploreWire.identifier(timeline)
      else { throw ExploreError.incomplete }
      return ExploreSegment(id: timeline, label: label, timelineID: timeline)
    }
    guard Set(timelines.map(\.id)).count == timelines.count else { throw ExploreError.conflict }
    let topics: [String]
    if let rawTopics = result.at(["contexts", "topics"]), rawTopics != .null {
      guard let rows = rawTopics.arrayValue, rows.count <= 128,
        rows.allSatisfy({ $0.stringValue != nil })
      else { throw ExploreError.malformed }
      topics = rows.compactMap(\.stringValue)
    } else {
      topics = []
    }
    return Self(
      id: id, title: ExploreWire.text(page.at(["article", "title"])), topics: topics,
      summary: ExploreWire.text(page.at(["article", "article_text", "text"])),
      disclaimer: ExploreWire.text(page.at(["disclaimer"])), timelines: timelines)
  }
}

extension ExploreTrend {
  public static func decode(_ value: JSONValue, info: JSONValue?, actions: JSONValue?) throws
    -> Self
  {
    try decode(value, info: info, table: TrendFeedbackTable(actions))
  }

  static func decode(_ value: JSONValue, info: JSONValue?, table: TrendFeedbackTable) throws
    -> Self
  {
    guard !PromotedContent.containsMarker(value) else { throw ExploreError.unavailable }
    guard let name = ExploreWire.text(value.at(["name"])), name.utf8.count <= 16_384 else {
      throw ExploreError.incomplete
    }
    return Self(
      name: name,
      context: ExploreWire.text(value.at(["trend_metadata", "domain_context"]))
        ?? ExploreWire.text(value.at(["social_context", "text"])),
      postCount: ExploreWire.text(value.at(["trend_metadata", "meta_description"])),
      target: ExploreTarget.parse(
        value.at(["trend_url", "url"])?.stringValue
          ?? value.at(["trend_metadata", "url", "url"])?.stringValue),
      feedback: TrendFeedbackMenu.decode(info: info, table: table))
  }
}

public enum ExploreWire {
  public static func identifier(_ value: String) -> Bool {
    ExploreTarget.isValidIdentifier(value)
  }
  public static func object(_ data: JSONValue) throws {
    guard data.objectValue != nil, data.at(["errors"]) == nil else { throw ExploreError.malformed }
  }
  static func text(_ value: JSONValue?) -> String? {
    value?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
  }
}
