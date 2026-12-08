public import RoostDomain
public import RoostIdentity

/// The private Likes timeline belongs to the requesting account, never a profile visitor.
public enum OwnLikesNormalizer {
  public static func cursorContext(user: String) -> String { "own-likes:" + user }

  public static func normalize(
    _ response: JSONValue, profile: NormalizationProfile, context: NormalizationContext
  ) async throws -> NormalizedBatch {
    guard context.query.timeline == .likes, let user = context.query.owner, !user.isEmpty,
      user == context.query.account.userID, context.query.child == nil,
      context.query.filter.isEmpty
    else { throw NormalizationError.unexpectedIdentity }
    guard response.at(["user", "result", "__typename"]) == .string("User") else {
      throw NormalizationError.missingTimeline
    }
    // The observed empty response omits rest_id. When X supplies one it must match the
    // requested account; a nested post author's identity cannot identify the timeline.
    if let actual = response.at(["user", "result", "rest_id"]), actual != .string(user) {
      throw NormalizationError.unexpectedIdentity
    }
    let batch = try await TimelineNormalizer.normalize(response, profile: profile, context: context)
    let cursors = batch.patch.cursors.mapValues { value in
      if case .value(let cursor) = value {
        return FieldInput.value(
          TimelineCursor(token: cursor.token, context: cursorContext(user: user)))
      }
      return value
    }
    return NormalizedBatch(
      entities: batch.entities,
      patch: TimelinePatch(
        query: batch.patch.query, direction: batch.patch.direction,
        instructions: (context.direction == .refresh ? [.clear] : []) + batch.patch.instructions,
        cursors: cursors), issues: batch.issues)
  }
}
