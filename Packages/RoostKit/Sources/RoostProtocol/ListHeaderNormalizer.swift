public import RoostDomain
public import RoostIdentity

/// A page read together with its subject: the list or community read by ID becomes the page's
/// header, pinned above the page's posts.
public enum PageHeader {
  /// The page's posts with its header above them. The header must be one pinned entry of the
  /// same page.
  public static func combining(_ header: NormalizedBatch, with timeline: NormalizedBatch) throws
    -> NormalizedBatch
  {
    guard header.patch.query == timeline.patch.query, header.patch.instructions.count == 1,
      case .pin = header.patch.instructions[0]
    else { throw NormalizationError.unexpectedIdentity }
    var entities = timeline.entities
    entities.users += header.entities.users.filter { user in
      !entities.users.contains { $0.id == user.id }
    }
    return NormalizedBatch(
      entities: entities,
      patch: TimelinePatch(
        query: timeline.patch.query, direction: timeline.patch.direction,
        instructions: timeline.patch.instructions + header.patch.instructions,
        cursors: timeline.patch.cursors),
      issues: header.issues + timeline.issues)
  }

  static func pinned(_ content: TimelineItemContent, id: String, context: NormalizationContext)
    -> TimelinePatch
  {
    let entry = TimelineEntry(
      id: EntryIdentity(query: context.query, entryID: id), sortIndex: "",
      content: .item(content))
    return TimelinePatch(
      query: context.query, direction: context.direction, instructions: [.pin(entry)],
      cursors: [:])
  }
}

/// A list's own page: the list read by ID (RWEB-012) is the page's header.
public enum ListHeaderNormalizer {
  public static let headerEntryID = "roost-list-header"

  public static func normalize(
    _ response: JSONValue, profile: NormalizationProfile, context: NormalizationContext
  ) throws -> NormalizedBatch {
    try Task.checkCancellation()
    guard let value = response.at(profile.timelinePath), value.objectValue != nil else {
      throw NormalizationError.missingTimeline
    }
    var state = NormalizationState(profile: profile, context: context)
    guard let list = state.list(value, path: profile.timelinePath) else {
      throw NormalizationError.malformedInstructions
    }
    guard context.query.timeline == .list, list.id == context.query.owner else {
      throw NormalizationError.unexpectedIdentity
    }
    return NormalizedBatch(
      entities: state.entities,
      patch: PageHeader.pinned(.list(list), id: headerEntryID, context: context),
      issues: state.issues)
  }

  /// The list's posts with its header above them.
  public static func combining(_ header: NormalizedBatch, with timeline: NormalizedBatch) throws
    -> NormalizedBatch
  {
    try PageHeader.combining(header, with: timeline)
  }
}

/// A community's own page: the community read by ID (RWEB-015) is the page's header, for
/// either of the page's orders.
public enum CommunityHeaderNormalizer {
  public static let headerEntryID = "roost-community-header"

  public static func normalize(
    _ response: JSONValue, profile: NormalizationProfile, context: NormalizationContext
  ) throws -> NormalizedBatch {
    try Task.checkCancellation()
    guard let value = response.at(profile.timelinePath), value.objectValue != nil else {
      throw NormalizationError.missingTimeline
    }
    var state = NormalizationState(profile: profile, context: context)
    guard let community = state.community(value, path: profile.timelinePath) else {
      throw NormalizationError.malformedInstructions
    }
    guard context.query.timeline == .community, community.id == context.query.owner else {
      throw NormalizationError.unexpectedIdentity
    }
    return NormalizedBatch(
      entities: state.entities,
      patch: PageHeader.pinned(.community(community), id: headerEntryID, context: context),
      issues: state.issues)
  }
}
