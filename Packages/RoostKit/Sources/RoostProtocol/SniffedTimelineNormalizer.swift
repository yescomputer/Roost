import Foundation
public import RoostDomain
public import RoostIdentity

/// Locates a URT `instructions` container within bounded depth and normalizes it with
/// `TimelineNormalizer`, preserving Roost's promoted-content filtering, cursor handling, and
/// entity union rules.
public enum SniffedTimelineNormalizer {
  public static let maximumSearchDepth = 10
  public static let maximumVisitedObjects = 128

  public static func discoverTimelinePath(in response: JSONValue) -> [String]? {
    guard response.objectValue != nil else { return nil }
    var queue: [(path: [String], value: JSONValue)] = [([], response)]
    var index = 0
    var visited = 0
    while index < queue.count, visited < maximumVisitedObjects {
      let current = queue[index]
      index += 1
      guard let dict = current.value.objectValue else { continue }
      visited += 1
      if dict["instructions"]?.arrayValue != nil {
        return current.path
      }
      guard current.path.count < maximumSearchDepth else { continue }
      for key in dict.keys.sorted() {
        guard let child = dict[key], child.objectValue != nil else { continue }
        queue.append((current.path + [key], child))
      }
    }
    return nil
  }

  @concurrent
  public static func normalize(
    _ response: JSONValue, profile: NormalizationProfile, context: NormalizationContext
  ) async throws -> NormalizedBatch {
    try Task.checkCancellation()
    guard let timelinePath = discoverTimelinePath(in: response) else {
      throw NormalizationError.missingTimeline
    }
    let resolved = try NormalizationProfile(
      name: profile.name,
      version: profile.version,
      timelinePath: timelinePath,
      indexUnit: profile.indexUnit,
      maximumDepth: profile.maximumDepth,
      maximumEntries: profile.maximumEntries)
    return try await TimelineNormalizer.normalize(response, profile: resolved, context: context)
  }
}
