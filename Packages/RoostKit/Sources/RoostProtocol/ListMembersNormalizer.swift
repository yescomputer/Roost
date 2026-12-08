public import RoostDomain
public import RoostIdentity

/// A member's user ID never becomes the list's subject. Refreshes replace the visible
/// directory and cursors remain confined to this list in the viewing account's query.
public enum ListMembersNormalizer {
  public static func cursorContext(list: String) -> String { "list-members:" + list }

  public static func normalize(
    _ response: JSONValue, profile: NormalizationProfile, context: NormalizationContext
  ) async throws -> NormalizedBatch {
    guard context.query.timeline == .listMembers, let list = context.query.owner,
      !list.isEmpty, context.query.child == nil, context.query.filter.isEmpty
    else { throw NormalizationError.unexpectedIdentity }
    if let actual = response.at(["list", "id_str"])?.stringValue, actual != list {
      throw NormalizationError.unexpectedIdentity
    }
    let batch = try await TimelineNormalizer.normalize(response, profile: profile, context: context)
    let cursors = batch.patch.cursors.mapValues { value in
      if case .value(let cursor) = value {
        return FieldInput.value(
          TimelineCursor(token: cursor.token, context: cursorContext(list: list)))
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
