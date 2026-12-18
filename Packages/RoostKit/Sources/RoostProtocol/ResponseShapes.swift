import Foundation
public import RoostDomain
public import RoostIdentity
import RoostLinks

/// How an endpoint's response becomes a timeline patch. Each request description declares one.
public enum TimelineResponseShape: String, Sendable, Codable {
  /// `instructions` under the profile's timeline path.
  case urt
  /// A complete first page requested without a cursor; an empty response clears stale rows.
  /// Further pages, where a record reviews them, add to the snapshot instead.
  case urtSnapshot
  case explorePage, exploreDirectory, exploreStory, exploreTimeline
  /// The pinned timelines list (XGQL-058): replaces the whole ordered set on every refresh.
  case pinnedTimelines
  case pinnableTimelines
  /// One post result (for example XGQL-074 GetPostById) shown as a detail page.
  case singlePost
  /// A reviewed user lookup, with one stable profile header and no pagination.
  case userProfile
  case userDirectory
  case ownLikes
  case editHistory
  case postInteractions
  case relationshipDirectory
  case hiddenReplies
  case listMembers
  /// A directory bound to one requested subject (`ScopedDirectoryNormalizer`).
  case scopedDirectory
  /// A community's members or moderators slice (`CommunityMemberSliceNormalizer`).
  case communityMemberSlice
  /// The Communities topic chips (`CommunityTopicNormalizer`).
  case communityTopics
  /// A list read by ID (RWEB-012), shown as its page's header.
  case listHeader
  /// A community read by ID (RWEB-015), shown as its page's header.
  case communityHeader
  /// Joined communities (XGQL-036). Its selection set has no page cursor, so the single page
  /// replaces the whole set.
  case communityMemberships
  /// User-configured read-only URT timeline whose `instructions` container path is discovered
  /// within bounded depth and normalized through `TimelineNormalizer`.
  case discoveredURT = "discovered-urt"

  public func normalize(
    _ response: JSONValue, profile: NormalizationProfile, context: NormalizationContext
  ) async throws -> NormalizedBatch {
    switch self {
    case .exploreTimeline:
      return try await ExploreNormalization.timeline(response, profile: profile, context: context)
    case .explorePage, .exploreDirectory:
      return try await ExploreNormalization.overview(
        response, profile: profile, context: context, directoryOnly: self == .exploreDirectory)
    case .exploreStory:
      return try ExploreNormalization.story(response, context: context)
    case .urt:
      return try await TimelineNormalizer.normalize(response, profile: profile, context: context)
    case .urtSnapshot:
      let batch = try await TimelineNormalizer.normalize(
        response, profile: profile, context: context)
      return NormalizedBatch(
        entities: batch.entities,
        patch: TimelinePatch(
          query: batch.patch.query, direction: batch.patch.direction,
          instructions: (batch.patch.direction == .refresh ? [.clear] : [])
            + batch.patch.instructions, cursors: batch.patch.cursors),
        issues: batch.issues)
    case .pinnedTimelines:
      return try PinnedTimelineNormalizer.normalize(response, profile: profile, context: context)
    case .pinnableTimelines:
      return try PinnedTimelineNormalizer.normalize(
        response, profile: profile, context: context, collectionKey: "pinnable_timelines")
    case .singlePost:
      return try SinglePostNormalizer.normalize(response, profile: profile, context: context)
    case .userProfile:
      return try UserProfileNormalizer.normalize(response, profile: profile, context: context)
    case .userDirectory:
      return try await UserDirectoryNormalizer.normalize(
        response, profile: profile, context: context)
    case .ownLikes:
      return try await OwnLikesNormalizer.normalize(response, profile: profile, context: context)
    case .editHistory:
      return try await EditHistoryNormalizer.normalize(response, profile: profile, context: context)
    case .postInteractions:
      return try await PostInteractionNormalizer.normalize(
        response, profile: profile, context: context)
    case .relationshipDirectory:
      return try await RelationshipDirectoryNormalizer.normalize(
        response, profile: profile, context: context)
    case .hiddenReplies:
      return try await HiddenReplyDirectoryNormalizer.normalize(
        response, profile: profile, context: context)
    case .listMembers:
      return try await ListMembersNormalizer.normalize(
        response, profile: profile, context: context)
    case .scopedDirectory:
      return try await ScopedDirectoryNormalizer.normalize(
        response, profile: profile, context: context)
    case .communityMemberSlice:
      return try CommunityMemberSliceNormalizer.normalize(
        response, profile: profile, context: context)
    case .communityTopics:
      return try CommunityTopicNormalizer.normalize(response, profile: profile, context: context)
    case .communityMemberships:
      return try CommunityMembershipNormalizer.normalize(
        response, profile: profile, context: context)
    case .listHeader:
      return try ListHeaderNormalizer.normalize(response, profile: profile, context: context)
    case .communityHeader:
      return try CommunityHeaderNormalizer.normalize(
        response, profile: profile, context: context)
    case .discoveredURT:
      return try await SniffedTimelineNormalizer.normalize(
        response, profile: profile, context: context)
    }
  }
}

/// Supported Home timelines in server order. Unknown kinds remain diagnostics, preventing
/// an incomplete collection from authorizing a whole-set replacement.
public enum PinnedTimelineNormalizer {
  public static func normalize(
    _ response: JSONValue, profile: NormalizationProfile, context: NormalizationContext,
    collectionKey: String = "pinned_timelines"
  ) throws -> NormalizedBatch {
    try Task.checkCancellation()
    guard let wrapper = response.at(profile.timelinePath), wrapper.objectValue != nil else {
      throw NormalizationError.missingTimeline
    }
    guard let items = wrapper.at([collectionKey])?.arrayValue else {
      throw NormalizationError.malformedInstructions
    }
    var state = NormalizationState(profile: profile, context: context)
    var entries: [TimelineEntry] = []
    var seen: Set<String> = []
    if items.count > profile.maximumEntries { state.issue(.budgetExceeded, [collectionKey]) }
    for (index, item) in items.prefix(profile.maximumEntries).enumerated() {
      let path = [collectionKey, String(index)]
      let content: TimelineItemContent
      let entryID: String
      switch state.type(item) {
      case "ListPinnedTimeline":
        guard let list = state.list(item.at(["list"]), path: path + ["list"]) else {
          state.issue(.missingIdentity, path + ["list"])
          continue
        }
        content = .list(list)
        entryID = "list-" + list.id
      case "CommunityPinnedTimeline":
        guard let community = state.community(item.at(["community_results", "result"]), path: path)
        else {
          state.issue(.missingIdentity, path + ["community_results"])
          continue
        }
        content = .community(community)
        entryID = "community-" + community.id
      case "TagPinnedTimeline":
        guard let tag = item.at(["tag"])?.stringValue, !tag.isEmpty, tag.utf8.count <= 1024,
          let name = item.at(["name"])?.stringValue, !name.isEmpty, name.utf8.count <= 4096
        else {
          state.issue(.missingIdentity, path)
          continue
        }
        let label = item.at(["tab_label"])?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        content = .topic(
          TopicTimelineSummary(
            id: tag, name: name, tabLabel: label, iconName: item.at(["icon_name"])?.stringValue))
        entryID = "topic-" + tag
      default:
        state.issue(.unknownType, path + [state.type(item) ?? "unknown"])
        continue
      }
      guard seen.insert(entryID).inserted else {
        state.issue(.aliasConflict, path)
        continue
      }
      // Server order is the only order; the sort key just keeps it stable and opaque.
      entries.append(
        TimelineEntry(
          id: EntryIdentity(query: context.query, entryID: entryID),
          sortIndex: String(index), content: .item(content)))
    }
    return NormalizedBatch(
      entities: state.entities,
      patch: TimelinePatch(
        query: context.query, direction: context.direction, instructions: [.clear, .add(entries)],
        cursors: [:]),
      issues: state.issues)
  }
}

extension NormalizationState {
  mutating func community(_ raw: JSONValue?, path: [String]) -> CommunitySummary? {
    guard let raw, raw.objectValue != nil, let id = identifier(raw),
      let name = raw.at(["name"])?.stringValue, !name.isEmpty
    else { return nil }
    let members: Int?
    if case .value(let value) = count(raw.at(["member_count"]), path: path + ["member_count"]) {
      members = value
    } else {
      members = nil
    }
    let description = raw.at(["description"])?.stringValue
    let rules = raw.at(["rules"])?.arrayValue?.compactMap { rule -> CommunityRule? in
      guard let name = rule.at(["name"])?.stringValue, !name.isEmpty else { return nil }
      let detail = rule.at(["description"])?.stringValue
      return CommunityRule(name: name, description: detail?.isEmpty == false ? detail : nil)
    }
    // Milliseconds since 1970, as a number; anything else stays unknown.
    let created: Date?
    switch raw.at(["created_at"]) {
    case .integer(let value)? where value > 0:
      created = Date(timeIntervalSince1970: Double(value) / 1000)
    case .number(let value)? where value.isFinite && value > 0:
      created = Date(timeIntervalSince1970: value / 1000)
    default: created = nil
    }
    let creator =
      raw.at(["creator_results", "result", "core", "screen_name"])?.stringValue
      ?? raw.at(["creator_results", "result", "legacy", "screen_name"])?.stringValue
    return CommunitySummary(
      id: id, name: name, memberCount: members, role: raw.at(["role"])?.stringValue,
      description: description?.isEmpty == false ? description : nil, rules: rules,
      joinPolicy: raw.at(["join_policy"])?.stringValue,
      joinActionType: raw.at(["actions", "join_action_result", "__typename"])?.stringValue,
      joinActionReason: raw.at(["actions", "join_action_result", "reason"])?.stringValue,
      question: raw.at(["question"])?.stringValue, createdAt: created,
      creatorUsername: creator?.isEmpty == false ? creator : nil,
      banner: SafeTextURL.parse(
        raw.at(["custom_banner_media", "media_info", "original_img_url"])?.stringValue))
  }
}

/// A detail response carries exactly the requested post. It replaces a local detail projection
/// and is read with the same rules as a timeline post, including reposts and unavailable states.
public enum SinglePostNormalizer {
  public static func normalize(
    _ response: JSONValue, profile: NormalizationProfile, context: NormalizationContext
  ) throws -> NormalizedBatch {
    try Task.checkCancellation()
    guard let wrapper = response.at(profile.timelinePath), wrapper.objectValue != nil else {
      throw NormalizationError.missingTimeline
    }
    var state = NormalizationState(profile: profile, context: context)
    let item = try state.item(
      .object(["__typename": .string("TimelineTweet"), "tweet_results": wrapper]), owner: "detail")
    guard case .post(let reference, let repost) = item else {
      throw NormalizationError.malformedInstructions
    }
    // A result for another post must never be shown under the requested post's route.
    let shown = repost?.outerPost ?? reference.identity
    if context.query.timeline == .post, let requested = context.query.owner,
      let shown, shown.postID != requested
    {
      throw NormalizationError.unexpectedIdentity
    }
    let id = shown?.postID ?? context.query.owner ?? "unknown"
    let entry = TimelineEntry(
      id: EntryIdentity(query: context.query, entryID: "post-" + id), sortIndex: "detail",
      content: .item(item))
    return NormalizedBatch(
      entities: state.entities,
      patch: TimelinePatch(
        query: context.query, direction: context.direction, instructions: [.clear, .add([entry])],
        cursors: [:]),
      issues: state.issues)
  }
}

/// A membership slice becomes community entries in response order. Without a documented cursor
/// no further page is requested.
public enum CommunityMembershipNormalizer {
  public static func normalize(
    _ response: JSONValue, profile: NormalizationProfile, context: NormalizationContext
  ) throws -> NormalizedBatch {
    try Task.checkCancellation()
    guard let slice = response.at(profile.timelinePath), slice.objectValue != nil else {
      throw NormalizationError.missingTimeline
    }
    guard let items = slice.at(["items_results"])?.arrayValue else {
      throw NormalizationError.malformedInstructions
    }
    var state = NormalizationState(profile: profile, context: context)
    var entries: [TimelineEntry] = []
    var seen: Set<String> = []
    if items.count > profile.maximumEntries { state.issue(.budgetExceeded, ["items_results"]) }
    for (index, item) in items.prefix(profile.maximumEntries).enumerated() {
      let path = ["items_results", String(index)]
      guard let community = state.community(item.at(["result"]), path: path) else {
        state.issue(.missingIdentity, path)
        continue
      }
      guard seen.insert(community.id).inserted else {
        state.issue(.aliasConflict, path)
        continue
      }
      entries.append(
        TimelineEntry(
          id: EntryIdentity(query: context.query, entryID: "community-" + community.id),
          sortIndex: String(index), content: .item(.community(community))))
    }
    return NormalizedBatch(
      entities: state.entities,
      patch: TimelinePatch(
        query: context.query, direction: context.direction, instructions: [.clear, .add(entries)],
        cursors: [:]),
      issues: state.issues)
  }
}
