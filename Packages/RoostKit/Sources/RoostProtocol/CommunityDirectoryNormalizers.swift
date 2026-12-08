import Foundation
public import RoostDomain
public import RoostIdentity

/// A community's members or moderators, as a slice rather than a timeline: `items_results`
/// users and `slice_info.next_cursor`. Members page by that cursor within this community and
/// directory; a slice without one ends the directory.
public enum CommunityMemberSliceNormalizer {
  public static func normalize(
    _ response: JSONValue, profile: NormalizationProfile, context: NormalizationContext
  ) throws -> NormalizedBatch {
    try Task.checkCancellation()
    let query = context.query
    guard query.timeline == .communityMembers, let community = query.owner, !community.isEmpty,
      query.child == nil || query.child == "moderators", query.filter.isEmpty,
      query.sort == "latest",
      context.direction == .refresh || (query.child == nil && context.direction == .append)
    else { throw NormalizationError.unexpectedIdentity }
    guard let slice = response.at(profile.timelinePath), slice.objectValue != nil else {
      throw NormalizationError.missingTimeline
    }
    guard let items = slice.at(["items_results"])?.arrayValue else {
      throw NormalizationError.malformedInstructions
    }
    var state = NormalizationState(profile: profile, context: context)
    var entries: [TimelineEntry] = []
    var seen: Set<UserIdentity> = []
    if items.count > profile.maximumEntries { state.issue(.budgetExceeded, ["items_results"]) }
    for (index, item) in items.prefix(profile.maximumEntries).enumerated() {
      guard let user = state.user(item) else { continue }
      guard seen.insert(user).inserted else {
        state.issue(.aliasConflict, ["items_results", String(index)])
        continue
      }
      // Within a page, server order; later pages sort below earlier ones by their cursor.
      entries.append(
        TimelineEntry(
          id: EntryIdentity(query: query, entryID: "member-" + user.userID),
          sortIndex: (999_999 - index).zeroPadded(toWidth: 6), content: .item(.user(user))))
    }
    var cursors: [CursorPosition: FieldInput<TimelineCursor>] = [:]
    var instructions: [TimelineInstruction] = context.direction == .refresh ? [.clear] : []
    instructions.append(.add(entries))
    if query.child == nil, let next = slice.at(["slice_info", "next_cursor"])?.stringValue,
      !next.isEmpty
    {
      cursors[.bottom] = .value(
        TimelineCursor(token: next, context: ScopedDirectoryNormalizer.cursorContext(query)))
    } else {
      instructions.append(.terminate(.append))
    }
    instructions.append(.terminate(.prepend))
    return NormalizedBatch(
      entities: state.entities,
      patch: TimelinePatch(
        query: query, direction: context.direction, instructions: instructions, cursors: cursors),
      issues: state.issues)
  }
}

/// The Communities topic chips. Each top-level topic becomes a topic item whose identity is the
/// opaque `topic_id`; it names an Explore filter, not a Home topic timeline.
public enum CommunityTopicNormalizer {
  public static func normalize(
    _ response: JSONValue, profile: NormalizationProfile, context: NormalizationContext
  ) throws -> NormalizedBatch {
    try Task.checkCancellation()
    let query = context.query
    guard query.timeline == .communityTopics, query.owner == query.account.userID,
      query.child == nil, query.filter.isEmpty, context.direction == .refresh
    else { throw NormalizationError.unexpectedIdentity }
    guard let topics = response.at(profile.timelinePath)?.arrayValue else {
      throw NormalizationError.missingTimeline
    }
    var state = NormalizationState(profile: profile, context: context)
    var entries: [TimelineEntry] = []
    var seen: Set<String> = []
    for (index, topic) in topics.prefix(64).enumerated() {
      let path = ["community_topics", String(index)]
      guard let id = topic.at(["topic_id"])?.stringValue, !id.isEmpty, id.utf8.count <= 64,
        let name = topic.at(["topic_name"])?.stringValue, !name.isEmpty, name.utf8.count <= 256
      else {
        state.issue(.missingIdentity, path)
        continue
      }
      guard seen.insert(id).inserted else {
        state.issue(.aliasConflict, path)
        continue
      }
      entries.append(
        TimelineEntry(
          id: EntryIdentity(query: query, entryID: "community-topic-" + id),
          sortIndex: (999 - index).zeroPadded(toWidth: 3),
          content: .item(.topic(TopicTimelineSummary(id: id, name: name)))))
    }
    if topics.count > 64 { state.issue(.budgetExceeded, ["community_topics"]) }
    return NormalizedBatch(
      entities: state.entities,
      patch: TimelinePatch(
        query: query, direction: context.direction,
        instructions: [.clear, .add(entries), .terminate(.append), .terminate(.prepend)],
        cursors: [:]),
      issues: state.issues)
  }
}
