import Foundation
import RoostContracts
import RoostDomain
import RoostIdentity
import RoostNetworking
import RoostPlatform
import RoostProtocol

extension ReviewedTimelineCatalog {
  func listProfile(_ typed: TimelineQuery, query: QueryIdentity, browser: BrowserProfile)
    -> TimelineRequestProfile?
  {
    switch typed {
    case .lists:
      return profile(.rweb002Web1, browser: browser, values: Self.cursorValues)
    case .list(_, let list):
      return profile(.rweb003Web1, browser: browser) {
        Self.cursorValues($0).merging(["listId": .string(list)]) { $1 }
      }
    case .listFollowers, .listSuggestions, .listDiscovery, .userLists:
      return listDirectoryProfile(typed, query: query, browser: browser)
    case .listMembers(_, let list):
      let acceptsCursor =
        registry.reviewed(.rweb028Web1)?
        .requestVariables.contains("cursor") == true
      return try? Self.profile(
        registry.reviewed(.rweb028Web1), browser: browser, shape: .listMembers,
        maximumRedirectHops: 0, maximumAttempts: 2
      ) { request in
        guard request.query == query else { throw TimelineReadError.unconfigured }
        var values: [String: JSONValue] = ["listId": .string(list)]
        switch request.direction {
        case .refresh: break
        case .append:
          guard acceptsCursor, let cursor = request.cursor, !cursor.token.isEmpty,
            cursor.context == ListMembersNormalizer.cursorContext(list: list)
          else { throw NormalizationError.unexpectedIdentity }
          values["cursor"] = .string(cursor.token)
        default: throw TimelineReadError.unconfigured
        }
        return values
      }
    default: return nil
    }
  }

  /// List directories bound to one subject. The subject and, where reviewed, the cursor come
  /// only from this query; a record without an observed older page sends only its first page.
  func listDirectoryProfile(
    _ typed: TimelineQuery, query: QueryIdentity, browser: BrowserProfile
  ) -> TimelineRequestProfile? {
    guard ScopedDirectoryNormalizer.accepts(query) else { return nil }
    let record: EndpointID
    let subject: [String: JSONValue]
    switch typed {
    case .listFollowers(_, let id):
      (record, subject) = (.rweb046Web1, ["listId": .string(id)])
    case .listSuggestions(_, let id):
      (record, subject) = (.rweb047Web1, ["listId": .string(id)])
    case .listDiscovery:
      (record, subject) = (.rweb048Web1, [:])
    case .userLists(let account, let userID, let section):
      switch section {
      case .memberships: (record, subject) = (.rweb049Web1, ["userId": .string(userID)])
      case .combined: (record, subject) = (.rweb050Web1, ["userId": .string(userID)])
      case .ownerships:
        (record, subject) = (
          .rweb051Web1,
          ["userId": .string(account.userID), "isListMemberTargetUserId": .string(userID)]
        )
      }
    default: return nil
    }
    let reviewed = registry.reviewed(record)
    let acceptsCursor = reviewed?.requestVariables.contains("cursor") == true
    return try? Self.profile(
      reviewed, browser: browser, shape: .scopedDirectory, maximumRedirectHops: 0,
      maximumAttempts: 2
    ) { request in
      guard request.query == query else { throw TimelineReadError.unconfigured }
      var values = subject
      switch request.direction {
      case .refresh: break
      case .append:
        guard acceptsCursor, let cursor = request.cursor, !cursor.token.isEmpty,
          cursor.context == ScopedDirectoryNormalizer.cursorContext(query)
        else { throw NormalizationError.unexpectedIdentity }
        values["cursor"] = .string(cursor.token)
      default: throw TimelineReadError.unconfigured
      }
      return values
    }
  }

  func homeProfile(sort: HomeTimelineSort, browser: BrowserProfile) -> TimelineRequestProfile? {
    switch sort {
    case .ranked:
      return profile(.xgql351Web1, browser: browser, values: Self.cursorValues)
    case .latest:
      return profile(.rweb001Web1, browser: browser, values: Self.cursorValues)
    }
  }

  func topicProfile(tag: String, query: QueryIdentity, browser: BrowserProfile)
    -> TimelineRequestProfile?
  {
    guard tag.utf8.count <= 1024 else { return nil }
    return try? Self.profile(
      registry.reviewed(.xgql351Web3), browser: browser,
      maximumRedirectHops: 0, maximumAttempts: 2
    ) { request in
      guard request.query == query else { throw TimelineReadError.unconfigured }
      var values: [String: JSONValue] = ["tag": .string(tag)]
      switch request.direction {
      case .refresh: break
      case .append:
        guard let cursor = request.cursor else { throw TimelineReadError.unconfigured }
        values["cursor"] = .string(cursor.token)
      default: throw TimelineReadError.unconfigured
      }
      return values
    }
  }

  func notificationsProfile(
    tab: NotificationTab, query: QueryIdentity, browser: BrowserProfile
  ) -> TimelineRequestProfile? {
    let endpoint: EndpointID = tab == .mentions ? .rweb008Web2 : .rweb008Web3
    let shape: TimelineResponseShape = tab == .mentions ? .urt : .urtSnapshot
    return try? Self.profile(
      registry.reviewed(endpoint), browser: browser, shape: shape,
      maximumRedirectHops: 0, maximumAttempts: 2
    ) { request in
      guard request.query == query else { throw TimelineReadError.unconfigured }
      switch request.direction {
      case .refresh: return ["count": .integer(20)]
      case .append:
        guard let next = request.cursor, !next.token.isEmpty else {
          throw TimelineReadError.unconfigured
        }
        return ["count": .integer(40), "cursor": .string(next.token)]
      default: throw TimelineReadError.unconfigured
      }
    }
  }

  func bookmarksProfile(
    searchFilter: String?, query: QueryIdentity, browser: BrowserProfile
  ) -> TimelineRequestProfile? {
    if let searchFilter {
      return try? Self.profile(
        registry.reviewed(.xgql250Web1), browser: browser, shape: .urtSnapshot,
        maximumRedirectHops: 0, maximumAttempts: 2
      ) { request in
        guard request.query == query else { throw TimelineReadError.unconfigured }
        switch request.direction {
        case .refresh: return ["rawQuery": .string(searchFilter)]
        case .append:
          guard let cursor = request.cursor, !cursor.token.isEmpty else {
            throw TimelineReadError.unconfigured
          }
          return ["rawQuery": .string(searchFilter), "cursor": .string(cursor.token)]
        default: throw TimelineReadError.unconfigured
        }
      }
    }
    // The web client asks for the first page without a cursor and for the next with the
    // Bottom cursor only; a refresh replaces the snapshot.
    return profile(.rweb007Web1, browser: browser, shape: .urtSnapshot) { request in
      switch request.direction {
      case .refresh: return [:]
      case .append: return Self.cursorValues(request)
      default: throw TimelineReadError.unconfigured
      }
    }
  }

  func communityTimelineProfile(
    id: String, sort: CommunityTimelineSort, browser: BrowserProfile
  ) -> TimelineRequestProfile? {
    let ranking: String =
      switch sort {
      case .top: "Relevance"
      case .latest: "Recency"
      }
    return profile(.rweb004Web1, browser: browser) {
      Self.cursorValues($0).merging([
        "communityId": .string(id), "rankingMode": .string(ranking),
      ]) { $1 }
    }
  }

  /// Community directories and the account's Communities pages. Each request carries only its
  /// observed variables, with the community, sort, search text and topic taken from this query.
  func communityDirectoryProfile(
    _ typed: TimelineQuery, query: QueryIdentity, browser: BrowserProfile
  ) -> TimelineRequestProfile? {
    let record: EndpointID
    var shape = TimelineResponseShape.scopedDirectory
    var subject: [String: JSONValue] = [:]
    // The members slices name their first page with an explicit null cursor, as observed.
    var nullFirstCursor = false
    var allowsPagination = true
    switch typed {
    case .communityMedia(_, let id):
      guard ScopedDirectoryNormalizer.accepts(query) else { return nil }
      (record, subject) = (.rweb052Web1, ["communityId": .string(id)])
    case .communityMembers(_, let id, let moderatorsOnly):
      record = moderatorsOnly ? .rweb054Web1 : .rweb053Web1
      shape = .communityMemberSlice
      subject = ["communityId": .string(id)]
      nullFirstCursor = true
      allowsPagination = !moderatorsOnly
    case .communitySearch(_, let id, let filter, let sort):
      guard ScopedDirectoryNormalizer.accepts(query) else { return nil }
      let mode = sort == .top ? "Likes" : "Recency"
      record = .rweb055Web1
      subject = [
        "communityId": .string(id), "query": .string(filter),
        "timelineRankingMode": .string(mode),
        "timelineId": .string("communityTweetSearch-\(id)-\(filter)-\(mode)"),
      ]
      nullFirstCursor = true
      allowsPagination = false
    case .communitiesFeed(_, _, let sort):
      guard ScopedDirectoryNormalizer.accepts(query) else { return nil }
      record = sort == .recent ? .rweb056Web1 : .rweb057Web1
    case .communitiesExplore(_, _, let topic):
      guard ScopedDirectoryNormalizer.accepts(query) else { return nil }
      record = .rweb058Web1
      if let topic { subject = ["topicId": .string(topic)] }
    case .communityDiscovery:
      guard ScopedDirectoryNormalizer.accepts(query) else { return nil }
      record = .rweb059Web1
    case .communityTopics(let account, let owner):
      guard owner == account.userID else { return nil }
      (record, shape) = (.rweb060Web1, .communityTopics)
    default: return nil
    }
    let reviewed = registry.reviewed(record)
    let acceptsCursor = reviewed?.requestVariables.contains("cursor") == true
    let (fixed, explicitNull) = (subject, nullFirstCursor)
    let pages = acceptsCursor && allowsPagination
    return try? Self.profile(
      reviewed, browser: browser, shape: shape, maximumRedirectHops: 0, maximumAttempts: 2
    ) { request in
      guard request.query == query else { throw TimelineReadError.unconfigured }
      var values = fixed
      switch request.direction {
      case .refresh:
        if explicitNull { values["cursor"] = .null }
      case .append:
        guard pages, let cursor = request.cursor, !cursor.token.isEmpty,
          cursor.context == ScopedDirectoryNormalizer.cursorContext(query)
        else { throw NormalizationError.unexpectedIdentity }
        values["cursor"] = .string(cursor.token)
      default: throw TimelineReadError.unconfigured
      }
      return values
    }
  }

  func searchProfile(
    filter: String, child: SearchChildFilter?, query: QueryIdentity, browser: BrowserProfile
  ) -> TimelineRequestProfile? {
    guard !filter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
    if child == .list {
      return try? Self.profile(registry.reviewed(.xgql398Web3), browser: browser) { request in
        guard request.query == query else { throw TimelineReadError.unconfigured }
        return Self.cursorValues(request).merging(["rawQuery": .string(filter)]) { _, new in new }
      }
    }
    let product = child?.product ?? "Top"
    let translatedBio = child?.translatedBio ?? true
    let rawQuery = child?.rawQuery(for: filter) ?? filter
    return profile(.xgql398Web1, browser: browser) {
      Self.cursorValues($0).merging([
        "rawQuery": .string(rawQuery), "product": .string(product),
        "withGrokTranslatedBio": .bool(translatedBio),
      ]) { $1 }
    }
  }
}
