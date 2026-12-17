import Foundation
public import RoostDomain
public import RoostIdentity
import RoostLinks
import RoostText

/// Pure response-to-domain normalizer for timeline payloads. Produces entity patches, timeline
/// instructions, directional cursors and non-fatal `DecodeIssue` diagnostics without UI or
/// persistence side effects. Malformed individual entries are isolated; missing required roots
/// fail the batch.
public enum TimelineNormalizer {
  /// The acknowledged create contains the same Tweet fragment as a timeline item.
  /// It seeds content only; it does not establish a fresh detail read or pagination.
  public static func createdPost(_ data: JSONValue, post: PostIdentity, owner: AccountRef) throws
    -> EntityDelta?
  {
    guard let result = data.at(["create_tweet", "tweet_results", "result"]) else { return nil }
    let profile = try NormalizationProfile(
      name: "created-post", version: 1, timelinePath: [], indexUnit: .unicodeScalar)
    var state = NormalizationState(
      profile: profile,
      context: NormalizationContext(
        query: QueryIdentity(account: owner.id, timeline: .post, owner: post.postID),
        direction: .refresh, responseRevision: "created-post"))
    guard try state.post(result).identity == post,
      state.entities.posts.contains(where: {
        $0.id == post && $0.author == .value(UserIdentity(userID: owner.id.userID))
      })
    else { return nil }
    return state.entities.restrictiveUnion()
  }

  @concurrent
  public static func normalize(
    _ response: JSONValue, profile: NormalizationProfile, context: NormalizationContext
  ) async throws -> NormalizedBatch {
    try Task.checkCancellation()
    guard let timeline = response.at(profile.timelinePath), timeline.objectValue != nil else {
      throw NormalizationError.missingTimeline
    }
    guard let raw = timeline.at(["instructions"])?.arrayValue else {
      throw NormalizationError.malformedInstructions
    }
    var state = NormalizationState(profile: profile, context: context)
    if let actions = timeline.at(["responseObjects", "feedbackActions"]) {
      if context.query.timeline == .home, context.query.sort == "ranked" {
        state.timelineFeedback = TimelineFeedbackTable(actions)
      }
      state.trendFeedback = TrendFeedbackTable(actions)
    }
    var instructions: [TimelineInstruction] = []
    if raw.count > profile.maximumEntries { state.issue(.budgetExceeded, ["instructions"]) }
    for item in raw.prefix(profile.maximumEntries) {
      try Task.checkCancellation()
      instructions += try state.instructions(item)
    }
    return NormalizedBatch(
      entities: state.entities.restrictiveUnion(),
      patch: TimelinePatch(
        query: context.query, direction: context.direction, instructions: instructions,
        cursors: state.cursors),
      issues: state.issues)
  }
}

extension NormalizationState {
  /// X ends a timeline in both directions with one `TopAndBottom` terminate instruction.
  mutating func instructions(_ value: JSONValue) throws -> [TimelineInstruction] {
    if PromotedContent.containsMarker(value, excludingModuleChildren: true) { return [] }
    guard let type = type(value) else {
      issue(.invalidItem, ["instructions", "__typename"])
      return []
    }
    switch type {
    case "TimelineTerminateTimeline"
    where value.at(["direction"])?.stringValue?.lowercased() == "topandbottom":
      return [.terminate(.prepend), .terminate(.append)]
    case "TimelineAddEntries":
      guard let entries = value.at(["entries"])?.arrayValue else {
        issue(.invalidItem, [type, "entries"])
        return []
      }
      var result: [TimelineEntry] = []
      var removedModuleIDs: [String] = []
      for raw in entries {
        guard consumedEntries < profile.maximumEntries else {
          issue(.budgetExceeded, ["entries"])
          break
        }
        guard let item = try entry(raw) else { continue }
        if shouldFlattenMediaModule(item), case .module(let children) = item.content {
          removedModuleIDs.append(item.id.entryID)
          result.append(contentsOf: flatten(children, sortIndex: item.sortIndex))
        } else {
          result.append(item)
        }
      }
      return removedModuleIDs.isEmpty ? [.add(result)] : [.remove(removedModuleIDs), .add(result)]
    case "TimelineAddToModule":
      let id = pick(value, [["module_entry_id"], ["moduleEntryId"]])?.stringValue
      let values = pick(value, [["module_items"], ["moduleItems"]])?.arrayValue
      guard let id, let values else {
        issue(.invalidItem, [type])
        return []
      }
      let children = try moduleItems(values, owner: id)
      if context.query.flattensMediaModules {
        return [.remove([id]), .add(flatten(children, sortIndex: ""))]
      }
      return [
        .addToModule(id, children, prepend: value.at(["prepend"])?.boolValue ?? false)
      ]
    default:
      return try instruction(value).map { [$0] } ?? []
    }
  }

  private func shouldFlattenMediaModule(_ entry: TimelineEntry) -> Bool {
    guard context.query.flattensMediaModules,
      case .module = entry.content,
      entry.purpose == nil,
      entry.moduleTitle == nil,
      entry.connectsPeople == nil
    else { return false }
    return true
  }

  private func flatten(_ children: [TimelineModuleItem], sortIndex: String) -> [TimelineEntry] {
    children.map { child in
      TimelineEntry(
        id: EntryIdentity(query: context.query, entryID: child.id),
        sortIndex: sortIndex,
        content: .item(child.content),
        feedback: child.feedback)
    }
  }

  mutating func instruction(_ value: JSONValue) throws -> TimelineInstruction? {
    if PromotedContent.containsMarker(value, excludingModuleChildren: true) { return nil }
    guard let type = type(value) else {
      issue(.invalidItem, ["instructions", "__typename"])
      return nil
    }
    switch type {
    case "TimelineRemoveEntries":
      let ids = pick(value, [["entryIds"], ["entry_ids"]])?.arrayValue?.compactMap(\.stringValue)
      guard let ids else {
        issue(.invalidItem, [type, "entry_ids"])
        return nil
      }
      return .remove(ids)
    case "TimelinePinEntry":
      guard let raw = value.at(["entry"]), let result = try entry(raw) else { return nil }
      return .pin(result)
    case "TimelineReplaceEntry":
      let id = pick(value, [["entry_id_to_replace"], ["entryIdToReplace"]])?.stringValue
      guard let id, let raw = value.at(["entry"]), let result = try entry(raw) else {
        issue(.invalidItem, [type])
        return nil
      }
      return .replace(id, result)
    case "TimelineTerminateTimeline":
      switch value.at(["direction"])?.stringValue?.lowercased() {
      case "top": return .terminate(.prepend)
      case "bottom": return .terminate(.append)
      default:
        issue(.unknownType, [type, "direction"])
        return .unknown(type)
      }
    case "TimelineClearCache": return .clear
    case "TimelineClearEntriesUnreadState": return .clearUnread
    case "TimelineMarkEntriesUnreadGreaterThanSortIndex":
      guard let index = pick(value, [["sort_index"], ["sortIndex"]])?.stringValue,
        !index.isEmpty, index.utf8.allSatisfy({ (48...57).contains($0) })
      else {
        issue(.invalidItem, [type, "sort_index"])
        return .unreadUnavailable
      }
      return .markUnreadGreaterThan(index)
    case "TimelineShowAlert":
      if let message = value.at(["alert", "rich_text", "text"])?.stringValue ?? value.at([
        "rich_text", "text",
      ])?.stringValue ?? value.at(["text"])?.stringValue {
        return .alert(message)
      }
      return .unknown(type)
    default:
      issue(.unknownType, ["instructions", type])
      return .unknown(type)
    }
  }

  mutating func entry(_ value: JSONValue) throws -> TimelineEntry? {
    try Task.checkCancellation()
    guard consumedEntries < profile.maximumEntries else {
      issue(.budgetExceeded, ["entries"])
      return nil
    }
    consumedEntries += 1
    if PromotedContent.containsMarker(value, excludingModuleChildren: true) { return nil }
    let id = pick(value, WirePaths.entryID)?.stringValue
    let sort = pick(value, WirePaths.entrySort)?.stringValue
    guard let id, !id.isEmpty, let content = value.at(["content"]) else {
      issue(.missingIdentity, ["entries", "entry_id"])
      return nil
    }
    if let cursor = cursor(content, owner: id) { cursors[cursor.0] = .value(cursor.1) }
    guard let sort, !sort.isEmpty else {
      issue(.missingIdentity, ["entries", "sort_index"])
      return nil
    }
    let parsed: TimelineEntryContent
    if type(content) == "TimelineTimelineModule" {
      guard let values = content.at(["items"])?.arrayValue else {
        issue(.invalidItem, [id, "items"])
        return nil
      }
      let children = try moduleItems(values, owner: id)
      if children.isEmpty, values.contains(where: { PromotedContent.containsMarker($0) }) {
        return nil
      }
      parsed = .module(children)
    } else {
      parsed = .item(try item(content, owner: id))
    }
    var entry = TimelineEntry(
      id: EntryIdentity(query: context.query, entryID: id), sortIndex: sort, content: parsed,
      purpose: type(content) == "TimelineTimelineModule"
        && content.at(["clientEventInfo", "component"])?.stringValue == "suggest_who_to_follow"
        && content.at(["clientEventInfo", "details", "timelinesDetails", "injectionType"])?
          .stringValue == "WhoToFollow"
        ? .followRecommendation : nil,
      feedback: feedback(content))
    entry.moduleTitle = content.at(["header", "text"])?.stringValue.flatMap {
      $0.isEmpty ? nil : $0
    }
    let more = content.at(["footer", "landingUrl", "url"])?.stringValue
    entry.connectsPeople = more.map {
      $0 == "twitter://connect_people" || $0 == "https://x.com/i/connect_people"
    }
    return entry
  }

  mutating func moduleItems(_ items: [JSONValue], owner: String) throws -> [TimelineModuleItem] {
    var result: [TimelineModuleItem] = []
    for value in items {
      try Task.checkCancellation()
      guard consumedEntries < profile.maximumEntries else {
        issue(.budgetExceeded, [owner, "items"])
        break
      }
      consumedEntries += 1
      if PromotedContent.containsMarker(value) { continue }
      let id = pick(value, WirePaths.entryID)?.stringValue
      guard let id, !id.isEmpty, let raw = value.at(["item"]) else {
        issue(.missingIdentity, [owner, "items"])
        continue
      }
      result.append(
        TimelineModuleItem(id: id, content: try item(raw, owner: owner), feedback: feedback(raw)))
    }
    return result
  }

  func feedback(_ value: JSONValue) -> TimelineFeedback? {
    guard context.query.timeline == .home, context.query.sort == "ranked" else { return nil }
    return TimelineFeedback.decode(
      keys: value.at(["feedbackInfo", "feedbackKeys"]), table: timelineFeedback)
  }

  mutating func item(_ wrapper: JSONValue, owner: String) throws -> TimelineItemContent {
    let value: JSONValue
    // Entries declare TimelineTimelineItem; module items (web conversation threads) are an
    // untyped `{itemContent: …}` wrapper. Both hold the item one level down.
    if type(wrapper) == "TimelineTimelineItem"
      || (type(wrapper) == nil && pick(wrapper, WirePaths.itemContent) != nil)
    {
      value = pick(wrapper, WirePaths.itemContent) ?? wrapper
    } else {
      value = wrapper
    }
    if let parsed = cursor(value, owner: owner) {
      cursors[parsed.0] = .value(parsed.1)
      return .cursor(parsed.0, parsed.1)
    }
    switch type(value) {
    case "TimelineTrend":
      do {
        return .trend(
          try ExploreTrend.decode(
            value, info: wrapper.at(["feedbackInfo"]), table: trendFeedback))
      } catch {
        issue(.invalidItem, [owner, "trend"])
        return .unknown(rawType: "TimelineTrend", link: nil)
      }
    case "TimelineFrame":
      // Its payload is opaque. Do not decode it, inspect its contents or adopt its URLs.
      return .unknown(rawType: "TimelineFrame", link: nil)
    case "TimelineTweet":
      guard let wrapper = pick(value, WirePaths.postResults) else {
        issue(.invalidItem, [owner, "tweet_results"])
        return .unknown(rawType: "TimelineTweet", link: nil)
      }
      let reference = try post(wrapper)
      var repost: RepostContext?
      if let id = reference.identity, let patch = entities.posts.last(where: { $0.id == id }),
        case .value(let original) = patch.repost
      {
        let author: UserIdentity?
        if case .value(let id) = patch.author { author = id } else { author = nil }
        repost = RepostContext(outerPost: id, actor: author, original: original)
      }
      return .post(reference, repost: repost)
    case "TimelineUser":
      if let raw = pick(value, [["user_results"], ["userResults"]]), let id = user(raw) {
        return .user(id)
      }
      issue(.missingIdentity, [owner, "user_results"])
      return .unknown(rawType: "TimelineUser", link: nil)
    case "TimelineLabel": return .label(value.at(["text"])?.stringValue ?? "")
    case "TimelineTile":
      guard let kind = value.at(["content", "contentType"])?.stringValue,
        ["TimelineTileContentStandard", "TimelineTileContentCallToAction"].contains(kind)
      else {
        issue(.unknownType, [owner, "tile", "contentType"])
        return .unknown(
          rawType: "TimelineTile", link: itemLink(value.at(["url", "url"])?.stringValue))
      }
      let titleKey = kind == "TimelineTileContentStandard" ? "title" : "text"
      guard let title = value.at(["content", titleKey])?.stringValue, !title.isEmpty else {
        issue(.invalidItem, [owner, "tile", "title"])
        return .unknown(rawType: "TimelineTile", link: nil)
      }
      return .tile(title: title, link: itemLink(value.at(["url", "url"])?.stringValue))
    case "TimelineCommunity":
      // Suggested communities (Communities Home and Discover new Communities).
      let raw = pick(value, [["community_results", "result"], ["communityResults", "result"]])
      if let summary = community(raw, path: [owner, "community_results"]) {
        return .community(summary)
      }
      issue(.missingIdentity, [owner, "community_results"])
      return .unknown(rawType: "TimelineCommunity", link: nil)
    case "TimelineTwitterList":
      if let summary = list(value.at(["list"]), path: [owner, "list"]) { return .list(summary) }
      issue(.missingIdentity, [owner, "list"])
      return .unknown(rawType: "TimelineTwitterList", link: nil)
    case "TimelineNotification":
      let message = try notificationMessage(value.at(["rich_message"]), owner: owner)
      let targets = try notificationTargets(value, owner: owner)
      return .notification(
        TimelineNotification(
          id: value.at(["id"])?.stringValue,
          icon: (value.at(["notification_icon"]) ?? value.at(["icon"]))?.stringValue,
          message: message, targets: targets,
          actors: notificationActors(value.at(["template", "from_users"]), owner: owner),
          createdAt: notificationTimestamp(value.at(["timestamp_ms"]), owner: owner),
          url: SafeTextURL.parse(value.at(["notification_url", "url"])?.stringValue)))
    default:
      let rawType = type(value) ?? "unknown"
      issue(.unknownType, [owner, rawType])
      return .unknown(
        rawType: rawType,
        link: itemLink(
          value.at(["url", "url"])?.stringValue ?? value.at(["url"])?.stringValue))
    }
  }

  private func itemLink(_ raw: String?) -> URL? {
    // Unknown widgets and tiles on discovery surfaces cannot introduce a Grok or external
    // execution entry point. Known trends use the closed ExploreTarget parser above.
    if [.explore, .exploreSegment, .newsStory, .connectPeople].contains(context.query.timeline) {
      return nil
    }
    return SafeTextURL.parse(raw)
  }

  /// A list needs an opaque ID and a name; everything else is optional display detail.
  mutating func list(_ raw: JSONValue?, path: [String]) -> ListSummary? {
    guard let raw, raw.objectValue != nil, let id = identifier(raw),
      let name = raw.at(["name"])?.stringValue, !name.isEmpty
    else { return nil }
    // The native shape says `accessibility`; the web client's says `mode`.
    let privacyKey = raw.at(["accessibility"]) != nil ? "accessibility" : "mode"
    let isPrivate: Bool?
    switch raw.at([privacyKey])?.stringValue?.lowercased() {
    case "private": isPrivate = true
    case "public": isPrivate = false
    case nil: isPrivate = nil
    default:
      isPrivate = nil
      issue(.unknownType, path + [privacyKey])
    }
    func number(_ key: String) -> Int? {
      if case .value(let value) = count(raw.at([key]), path: path + [key]) { return value }
      return nil
    }
    let description = raw.at(["description"])?.stringValue
    let ownerResult = raw.at(["owner_results", "result"]) ?? raw.at(["user_results", "result"])
    let owner = ownerResult?.at(["core", "screen_name"])?.stringValue
    return ListSummary(
      id: id, name: name, description: description?.isEmpty == false ? description : nil,
      isPrivate: isPrivate, memberCount: number("member_count"),
      ownerUsername: owner?.isEmpty == false ? owner : nil,
      subscriberCount: number("subscriber_count"), following: raw.at(["following"])?.boolValue,
      ownerID: ownerResult.flatMap { identifier($0) },
      // Elsewhere `is_member` describes the viewer; only this read names a target user.
      isMember: context.query.timeline == .userLists && context.query.child == "ownerships"
        ? raw.at(["is_member"])?.boolValue : nil)
  }

  mutating func cursor(_ value: JSONValue, owner: String) -> (CursorPosition, TimelineCursor)? {
    guard type(value) == "TimelineTimelineCursor" else { return nil }
    let kind = pick(value, WirePaths.cursorType)?.stringValue ?? "unknown"
    guard let token = value.at(["value"])?.stringValue, !token.isEmpty else {
      issue(.invalidItem, [owner, "cursor", "value"])
      return nil
    }
    let position: CursorPosition
    switch kind.lowercased() {
    case "top": position = .top
    case "bottom": position = .bottom
    case "gap": position = .gap(owner)
    case "showmore", "showmorethreads": position = .showMore(owner)
    default:
      position = .unknown(kind)
      issue(.unknownType, [owner, "cursor_type"])
    }
    return (position, TimelineCursor(token: token))
  }
}
