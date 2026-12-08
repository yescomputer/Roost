import Foundation
public import RoostDomain
public import RoostIdentity

public enum ExploreNormalization {
  public static func timeline(
    _ data: JSONValue, profile: NormalizationProfile, context: NormalizationContext
  ) async throws -> NormalizedBatch {
    try ExploreWire.object(data)
    let batch = try await TimelineNormalizer.normalize(data, profile: profile, context: context)
    let scope = ScopedDirectoryNormalizer.cursorContext(context.query)
    let cursors = batch.patch.cursors.mapValues { value in
      if case .value(let cursor) = value {
        return FieldInput.value(TimelineCursor(token: cursor.token, context: scope))
      }
      return value
    }
    let unpaged = context.query.timeline == .connectPeople
    return NormalizedBatch(
      entities: batch.entities,
      patch: TimelinePatch(
        query: context.query, direction: context.direction,
        instructions: (context.direction == .refresh ? [.clear] : []) + batch.patch.instructions
          + (unpaged ? [.terminate(.append), .terminate(.prepend)] : []),
        cursors: unpaged ? [:] : cursors), issues: batch.issues)
  }
  public static func overview(
    _ data: JSONValue, profile: NormalizationProfile, context: NormalizationContext,
    directoryOnly: Bool
  ) async throws -> NormalizedBatch {
    let overview = try ExploreOverview.decode(data)
    var batch: NormalizedBatch
    if directoryOnly {
      batch = NormalizedBatch(
        entities: EntityDelta(),
        patch: TimelinePatch(query: context.query, direction: context.direction, instructions: []),
        issues: [])
    } else {
      let timeline = try NormalizationProfile(
        name: profile.name, version: profile.version,
        timelinePath: ["explore_page", "body", "initialTimeline", "timeline", "timeline"],
        indexUnit: profile.indexUnit, maximumDepth: profile.maximumDepth,
        maximumEntries: profile.maximumEntries)
      batch = try await Self.timeline(data, profile: timeline, context: context)
    }
    batch.exploreOverview = overview
    return batch
  }
  public static func story(_ data: JSONValue, context: NormalizationContext) throws
    -> NormalizedBatch
  {
    guard let id = context.query.owner else { throw ExploreError.staleTarget }
    let story = try ExploreStory.decode(data, id: id)
    var batch = NormalizedBatch(
      entities: EntityDelta(),
      patch: TimelinePatch(query: context.query, direction: context.direction, instructions: []),
      issues: [])
    batch.exploreStory = story
    return batch
  }
}
