public import RoostDomain
public import RoostIdentity

/// The observed public history is a complete, terminal snapshot. An old version's
/// visibility wrapper grants reading only in this page; it never grants interactions, whatever
/// set of limited actions X lists for it.
public enum EditHistoryNormalizer {
  public static func normalize(
    _ response: JSONValue, profile: NormalizationProfile, context: NormalizationContext
  ) async throws -> NormalizedBatch {
    try Task.checkCancellation()
    guard context.query.timeline == .editHistory, let owner = context.query.owner,
      !owner.isEmpty, owner.utf8.count <= 1024, context.query.child == nil,
      context.query.filter.isEmpty, context.direction == .refresh
    else { throw NormalizationError.unexpectedIdentity }
    guard let timeline = response.at(profile.timelinePath),
      let instructions = timeline.at(["instructions"])?.arrayValue
    else { throw NormalizationError.missingTimeline }
    var state = NormalizationState(profile: profile, context: context)
    // The versions are the modules of the page's entry instructions; other instructions and
    // entries (cursors, terminations) carry no version.
    let entries =
      instructions
      .filter { state.type($0) == "TimelineAddEntries" }
      .flatMap { $0.at(["entries"])?.arrayValue ?? [] }
      .filter { $0.at(["content", "__typename"])?.stringValue == "TimelineTimelineModule" }
    guard !entries.isEmpty else { throw NormalizationError.malformedInstructions }
    var posts: [(id: String, author: String, versions: [String])] = []
    var historical: Set<PostIdentity> = []
    var adapted: [JSONValue] = []
    var entryIDs: Set<String> = []
    for entry in entries {
      guard var entryObject = entry.objectValue,
        let entryID = entry.at(["entryId"])?.stringValue, !entryID.isEmpty,
        entryIDs.insert(entryID).inserted,
        var content = entry.at(["content"])?.objectValue,
        content["__typename"]?.stringValue == "TimelineTimelineModule",
        let items = content["items"]?.arrayValue, !items.isEmpty,
        items.count <= 128, items.count + posts.count <= 128
      else { throw NormalizationError.malformedInstructions }
      var adaptedItems: [JSONValue] = []
      var latestModule = false
      for item in items {
        guard let wrapper = item.at(["item", "itemContent", "tweet_results", "result"])
        else { throw NormalizationError.malformedInstructions }
        let isHistorical = wrapper.at(["__typename"])?.stringValue == "TweetWithVisibilityResults"
        let base: JSONValue
        if isHistorical {
          guard let inner = wrapper.at(["tweet"]),
            inner.at(["__typename"]) == nil || inner.at(["__typename"])?.stringValue == "Tweet"
          else { throw NormalizationError.malformedInstructions }
          base = inner
        } else {
          guard wrapper.at(["__typename"])?.stringValue == "Tweet" else {
            throw NormalizationError.malformedInstructions
          }
          base = wrapper
        }
        guard let id = base.at(["rest_id"])?.stringValue,
          let author = base.at(["core", "user_results", "result", "rest_id"])?.stringValue,
          !author.isEmpty,
          case .value(let history) = state.editHistory(base, post: PostIdentity(postID: id)),
          history.versions.last?.postID == owner,
          (id == owner) != isHistorical
        else { throw NormalizationError.unexpectedIdentity }
        posts.append((id, author, history.versions.map(\.postID)))
        latestModule = latestModule || id == owner
        if isHistorical { historical.insert(PostIdentity(postID: id)) }
        // Unwrap only after the complete family, author and restrictions are validated.
        adaptedItems.append(
          replacing(item, at: ["item", "itemContent", "tweet_results", "result"], with: base))
      }
      guard !latestModule || items.count == 1 else { throw NormalizationError.unexpectedIdentity }
      let label: JSONValue = .object([
        "entryId": .string(entryID + ":heading"),
        "item": .object([
          "itemContent": .object([
            "__typename": .string("TimelineLabel"),
            "text": .string(latestModule ? "Latest post" : "Version history"),
          ])
        ]),
      ])
      // A heading is a child of the original module, preserving every wire entry identity.
      content["items"] = .array([label] + adaptedItems)
      entryObject["content"] = .object(content)
      adapted.append(.object(entryObject))
    }
    guard let first = posts.first, posts.count >= 2,
      Set(posts.map(\.id)).count == posts.count,
      Set(first.versions) == Set(posts.map(\.id)),
      posts.allSatisfy({ $0.author == first.author && $0.versions == first.versions }),
      posts.filter({ $0.id == owner }).count == 1, !historical.isEmpty
    else { throw NormalizationError.unexpectedIdentity }
    let localProfile = try NormalizationProfile(
      name: profile.name, version: profile.version, timelinePath: [], indexUnit: profile.indexUnit,
      maximumDepth: profile.maximumDepth, maximumEntries: profile.maximumEntries)
    let normalized = try await TimelineNormalizer.normalize(
      .object([
        "instructions": .array([
          .object(["__typename": .string("TimelineClearCache")]),
          .object(["__typename": .string("TimelineAddEntries"), "entries": .array(adapted)]),
          .object(["__typename": .string("TimelineTerminateTimeline"), "direction": .string("Top")]
          ),
          .object([
            "__typename": .string("TimelineTerminateTimeline"), "direction": .string("Bottom"),
          ]),
        ])
      ]), profile: localProfile, context: context)
    guard normalized.patch.cursors.isEmpty,
      !normalized.issues.contains(where: {
        [.budgetExceeded, .missingIdentity, .unknownType, .aliasConflict].contains($0.reason)
      }), Set(posts.map(\.id)).isSubset(of: Set(normalized.entities.posts.map { $0.id.postID }))
    else { throw NormalizationError.malformedInstructions }
    var entities = normalized.entities
    for index in entities.postViewers.indices
    where historical.contains(entities.postViewers[index].post) {
      entities.postViewers[index].visibility = .value(.historicalVersion)
    }
    return NormalizedBatch(entities: entities, patch: normalized.patch, issues: normalized.issues)
  }

  private static func replacing(_ value: JSONValue, at path: [String], with replacement: JSONValue)
    -> JSONValue
  {
    guard let key = path.first, var object = value.objectValue, let child = object[key] else {
      return path.isEmpty ? replacement : value
    }
    object[key] = replacing(child, at: Array(path.dropFirst()), with: replacement)
    return .object(object)
  }
}
