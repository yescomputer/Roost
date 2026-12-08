public import RoostDomain
public import RoostIdentity

/// A viewing account's server directory. Presence never invents relationship Booleans;
/// changes continue to use the independent, fresh user lookup.
public enum RelationshipDirectoryNormalizer {
  public static func normalize(
    _ response: JSONValue, profile: NormalizationProfile, context: NormalizationContext
  ) async throws -> NormalizedBatch {
    guard context.query.timeline == .relationshipDirectory,
      context.query.owner == context.query.account.userID,
      ["blocked", "muted"].contains(context.query.child ?? ""),
      context.query.filter.isEmpty, response.at(["viewer"])?.objectValue != nil
    else { throw NormalizationError.unexpectedIdentity }
    if let id = response.at(["viewer", "rest_id"])?.stringValue,
      id != context.query.account.userID
    {
      throw NormalizationError.unexpectedIdentity
    }
    let batch = try await TimelineNormalizer.normalize(response, profile: profile, context: context)
    return NormalizedBatch(
      entities: batch.entities,
      patch: TimelinePatch(
        query: batch.patch.query, direction: batch.patch.direction,
        instructions: (context.direction == .refresh ? [.clear] : []) + batch.patch.instructions,
        cursors: batch.patch.cursors), issues: batch.issues)
  }
}
