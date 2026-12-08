import Foundation
public import RoostDomain
public import RoostIdentity

/// A profile lookup is one user, separate from the user suggestions in its posts timeline.
public enum UserProfileNormalizer {
  public static let headerEntryID = ProfileHeaderEntry.entryID

  public static func cursorContext(
    _ user: UserIdentity, section: String? = nil, filter: String = ""
  ) -> String {
    guard let section else { return "profile-user:" + user.userID }
    // Opaque IDs can contain delimiters; length framing keeps the full tuple unambiguous.
    return "profile-section:"
      + [user.userID, section, filter].map {
        String($0.utf8.count) + ":" + $0
      }.joined()
  }

  /// The account a profile cursor belongs to, read back from its context.
  public static func cursorUser(_ context: String?) -> String? {
    guard let context else { return nil }
    if context.hasPrefix("profile-user:") {
      let id = String(context.dropFirst("profile-user:".count))
      return id.isEmpty ? nil : id
    }
    guard context.hasPrefix("profile-section:") else { return nil }
    let framed = context.dropFirst("profile-section:".count)
    guard let colon = framed.firstIndex(of: ":"), let length = Int(framed[..<colon]) else {
      return nil
    }
    guard let id = String(framed[framed.index(after: colon)...].utf8.prefix(length)), !id.isEmpty
    else { return nil }
    return id
  }

  /// A further posts page read without a new profile lookup: its cursors keep the profile's
  /// context, and the header the first page installed stays in place.
  public static func continuing(_ timeline: NormalizedBatch, user: UserIdentity) -> NormalizedBatch
  {
    var cursors = timeline.patch.cursors
    for (position, value) in cursors {
      if case .value(let cursor) = value {
        cursors[position] = .value(
          TimelineCursor(
            token: cursor.token,
            context: cursorContext(
              user, section: timeline.patch.query.child, filter: timeline.patch.query.filter)))
      }
    }
    var batch = NormalizedBatch(
      entities: timeline.entities,
      patch: TimelinePatch(
        query: timeline.patch.query, direction: timeline.patch.direction,
        instructions: [.remove(["local-detail"])] + timeline.patch.instructions,
        cursors: cursors),
      issues: timeline.issues)
    batch.requestObservation = timeline.requestObservation
    return batch
  }

  public static func combining(
    _ header: NormalizedBatch, with timeline: NormalizedBatch, reset: Bool
  ) throws -> NormalizedBatch {
    guard header.patch.query == timeline.patch.query, header.entities.users.count == 1,
      let user = header.entities.users.first
    else { throw NormalizationError.unexpectedIdentity }
    var entities = timeline.entities
    // The explicit profile lookup is authoritative for that user's fields, independent of
    // older copies embedded in posts. Recommended users remain ordinary timeline users.
    entities.users.removeAll { $0.id == user.id }
    entities.users += header.entities.users
    entities.relationships.removeAll { $0.user == user.id }
    entities.relationships += header.entities.relationships
    var cursors = timeline.patch.cursors
    for (position, value) in cursors {
      if case .value(let cursor) = value {
        cursors[position] = .value(
          TimelineCursor(
            token: cursor.token,
            context: cursorContext(
              user.id, section: timeline.patch.query.child, filter: timeline.patch.query.filter)))
      }
    }
    return NormalizedBatch(
      entities: entities,
      patch: TimelinePatch(
        query: timeline.patch.query, direction: timeline.patch.direction,
        instructions: (reset ? [.clear] : [.remove(["local-detail"])])
          + timeline.patch.instructions + header.patch.instructions, cursors: cursors),
      issues: header.issues + timeline.issues)
  }

  public static func normalize(
    _ response: JSONValue, profile: NormalizationProfile, context: NormalizationContext
  ) throws -> NormalizedBatch {
    try Task.checkCancellation()
    guard let raw = response.at(profile.timelinePath), var object = raw.objectValue else {
      throw NormalizationError.missingTimeline
    }
    // ID lookups can identify an unavailable account even when X omits its rest_id.
    // A username lookup cannot safely invent the account ID after reassignment.
    if object["__typename"]?.stringValue == "UserUnavailable", object["rest_id"] == nil,
      [TimelineKind.user, .userLookupID].contains(context.query.timeline),
      let requested = context.query.owner, !requested.isEmpty
    {
      object["rest_id"] = .string(requested)
    }
    let value = JSONValue.object(object)
    var state = NormalizationState(profile: profile, context: context)
    guard let id = state.user(value), let user = state.entities.users.first else {
      throw NormalizationError.malformedInstructions
    }
    if [TimelineKind.user, .userLookupID].contains(context.query.timeline),
      let requested = context.query.owner,
      id.userID != requested
    {
      throw NormalizationError.unexpectedIdentity
    }
    if [TimelineKind.userName, .userLookup].contains(context.query.timeline),
      let requested = context.query.owner
    {
      // A suspended or deactivated account answers its handle without naming it; a handle that
      // is named must be the one asked for.
      if case .value(let name) = user.username {
        guard name.caseInsensitiveCompare(requested) == .orderedSame else {
          throw NormalizationError.unexpectedIdentity
        }
      } else if object["__typename"]?.stringValue != "UserUnavailable" {
        throw NormalizationError.unexpectedIdentity
      }
    }
    let header = TimelineEntry(
      id: EntryIdentity(query: context.query, entryID: headerEntryID),
      sortIndex: "profile", content: .item(.user(id)))
    return NormalizedBatch(
      entities: state.entities,
      patch: TimelinePatch(
        query: context.query, direction: context.direction,
        instructions: [.pin(header)], cursors: [:]), issues: state.issues)
  }
}
