public import RoostDomain
public import RoostIdentity

public enum HiddenReplyDirectoryNormalizer {
  public static func normalize(
    _ response: JSONValue, profile: NormalizationProfile,
    context: NormalizationContext
  ) async throws -> NormalizedBatch {
    guard context.query.timeline == .hiddenReplies, let root = context.query.owner,
      !root.isEmpty, context.query.child == nil, context.query.filter.isEmpty
    else {
      throw NormalizationError.unexpectedIdentity
    }
    _ = try HiddenRepliesSnapshot.decode(response, root: PostIdentity(postID: root))
    let batch = try await TimelineNormalizer.normalize(response, profile: profile, context: context)
    return NormalizedBatch(
      entities: batch.entities,
      patch: TimelinePatch(
        query: batch.patch.query, direction: batch.patch.direction,
        instructions: [.clear] + batch.patch.instructions, cursors: batch.patch.cursors),
      issues: batch.issues)
  }
}
