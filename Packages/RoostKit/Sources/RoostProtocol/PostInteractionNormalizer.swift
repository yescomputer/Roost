public import RoostDomain
public import RoostIdentity

/// These lists describe the visible results returned for one post and viewing account.
/// Counts on the focal post cannot establish which people or quotes are readable.
public enum PostInteractionNormalizer {
  public static func cursorContext(account: AccountID, post: String, directory: String) -> String {
    "post-interactions:"
      + [account.provider.rawValue, account.userID, directory, post]
      .map { String($0.utf8.count) + ":" + $0 }.joined()
  }

  public static func normalize(
    _ response: JSONValue, profile: NormalizationProfile, context: NormalizationContext
  ) async throws -> NormalizedBatch {
    guard context.query.timeline == .postInteractions, let post = context.query.owner,
      !post.isEmpty, let directory = context.query.child,
      ["quotes", "reposts", "likes"].contains(directory), context.query.filter.isEmpty,
      context.query.sort == "latest", context.query.topic == nil,
      context.query.excludedTopicIDs.isEmpty,
      context.direction == .refresh || (directory == "reposts" && context.direction == .append)
    else { throw NormalizationError.unexpectedIdentity }
    let batch = try await TimelineNormalizer.normalize(response, profile: profile, context: context)
    guard
      batch.patch.instructions.contains(where: {
        if case .add = $0 { return true }
        return false
      })
    else { throw NormalizationError.malformedInstructions }
    if directory == "quotes",
      batch.issues.contains(where: { $0.path == ["quoted_status_result", "rest_id"] })
    {
      throw NormalizationError.unexpectedIdentity
    }
    // An item that does not belong in this directory is left out and the rest of the page
    // stays. A page none of whose results belongs here answers another request.
    var filter = DirectoryItemFilter { item in
      switch (directory, item) {
      case ("reposts", .user), ("likes", .user): return true
      case ("quotes", .post(let reference, let repost)):
        guard repost == nil else { return false }
        // An unavailable quote remains a placeholder. A readable result must itself quote
        // this focal post, rather than showing a nested source or an unrelated search hit.
        guard case .present(let id) = reference else { return true }
        guard id.postID != post,
          let patch = batch.entities.posts.first(where: { $0.id == id }),
          case .value(let quoted) = patch.quote
        else { return false }
        return quoted.identity?.postID == post
      default: return false
      }
    }
    let instructions = filter.keep(batch.patch.instructions)
    guard !filter.rejectedEverything else { throw NormalizationError.unexpectedIdentity }
    let cursors: [CursorPosition: FieldInput<TimelineCursor>] =
      directory != "reposts"
      ? [:]
      : batch.patch.cursors.mapValues { value in
        if case .value(let cursor) = value {
          return FieldInput.value(
            TimelineCursor(
              token: cursor.token,
              context: cursorContext(
                account: context.query.account, post: post, directory: directory)))
        }
        return value
      }
    return NormalizedBatch(
      entities: batch.entities,
      patch: TimelinePatch(
        query: batch.patch.query, direction: batch.patch.direction,
        instructions: (context.direction == .refresh ? [.clear] : []) + instructions
          + (directory != "reposts" ? [.terminate(.append), .terminate(.prepend)] : []),
        cursors: cursors), issues: batch.issues)
  }
}
