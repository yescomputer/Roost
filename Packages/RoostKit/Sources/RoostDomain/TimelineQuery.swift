public import Foundation
public import RoostIdentity

public nonisolated enum UserProfileSection: String, Hashable, Sendable, CaseIterable {
  case replies, reposts, media, articles
}

public nonisolated enum UserMediaFilter: String, Hashable, Sendable, CaseIterable {
  case photos, videos
}

public nonisolated enum UserPostsKind: Hashable, Sendable {
  case posts
  case replies
  case media(UserMediaFilter)
  case articles
  case reposts

  public init?(child: String?, filter: String) {
    switch (child, filter) {
    case (nil, ""): self = .posts
    case (UserProfileSection.replies.rawValue?, ""): self = .replies
    case (UserProfileSection.media.rawValue?, let raw):
      guard let media = UserMediaFilter(rawValue: raw) else { return nil }
      self = .media(media)
    case (UserProfileSection.articles.rawValue?, ""): self = .articles
    case (UserProfileSection.reposts.rawValue?, ""): self = .reposts
    default: return nil
    }
  }

  public var child: String? {
    switch self {
    case .posts: nil
    case .replies: UserProfileSection.replies.rawValue
    case .media: UserProfileSection.media.rawValue
    case .articles: UserProfileSection.articles.rawValue
    case .reposts: UserProfileSection.reposts.rawValue
    }
  }

  public var filter: String {
    switch self {
    case .media(let media): media.rawValue
    case .posts, .replies, .articles, .reposts: ""
    }
  }
}

public nonisolated enum UserDirectorySection: String, Hashable, Sendable, CaseIterable {
  case followers, following, verified, known
}

public nonisolated enum UserListsSection: String, Hashable, Sendable, CaseIterable {
  case memberships, combined, ownerships
}

public nonisolated enum RelationshipDirectorySection: String, Hashable, Sendable, CaseIterable {
  case blocked, muted
}

public nonisolated enum PostInteractionsSection: String, Hashable, Sendable, CaseIterable {
  case reposts, likes, quotes
}

public nonisolated enum CommunityFeedSort: String, Hashable, Sendable, CaseIterable {
  case recent, trending
}

public nonisolated enum ConnectPeopleSection: String, Hashable, Sendable, CaseIterable {
  case creators
}

public nonisolated enum SearchChildFilter: String, Hashable, Sendable, CaseIterable {
  case live, user, image, video, list

  public var product: String {
    switch self {
    case .live: "Latest"
    case .user: "People"
    case .image, .video: "Media"
    case .list: "Lists"
    }
  }

  public var translatedBio: Bool {
    switch self {
    case .user: true
    case .live, .image, .video, .list: false
    }
  }

  public func rawQuery(for filter: String) -> String {
    switch self {
    case .image: "(\(filter)) filter:images"
    case .video: "(\(filter)) filter:videos"
    case .live, .user, .list: filter
    }
  }
}

/// Validated owner identifier for a `.custom` timeline query, pairing a parsed `UUID` with its
/// exact original wire/cache string so mismatched values cannot be constructed through public API.
public nonisolated struct CustomTimelineOwner: Hashable, Sendable {
  public let sourceID: UUID
  public let rawValue: String

  public init(sourceID: UUID) {
    self.sourceID = sourceID
    self.rawValue = sourceID.uuidString
  }

  public init?(rawValue: String) {
    guard let parsed = UUID(uuidString: rawValue) else { return nil }
    self.sourceID = parsed
    self.rawValue = rawValue
  }
}

/// Strongly-typed representation of a paginated timeline query.
///
/// Derives the exact `QueryIdentity` used for disk cache SHA-256 keys, cursor scoping,
/// and store slot keys without relying on untyped magic strings at production call sites.
public nonisolated enum TimelineQuery: Hashable, Sendable {
  case home(account: AccountID, sort: HomeTimelineSort, excludedTopicIDs: [String] = [])
  /// Following in X's popular order (`HomeLatestTimeline` with ranking): its own query beside
  /// `.home(sort: .latest)`, so the two orders never share posts, cursors or reading position.
  case followingPopular(account: AccountID)
  case post(
    account: AccountID, id: PostIdentity, sort: ReplySort = .relevance,
    legacyExplicitRelevanceKey: Bool = false)
  case userByID(
    account: AccountID, user: UserIdentity, section: UserProfileSection? = nil, filter: String = "")
  case userByUsername(
    account: AccountID, username: String, section: UserProfileSection? = nil, filter: String = "")
  case userPosts(account: AccountID, owner: String? = nil, kind: UserPostsKind = .posts)
  case userDirectory(account: AccountID, userID: String, section: UserDirectorySection)
  case bookmarks(account: AccountID, searchFilter: String? = nil)
  case notifications(account: AccountID, tab: NotificationTab = .all)
  case lists(account: AccountID, owner: String? = nil)
  case list(account: AccountID, id: String)
  case listMembers(account: AccountID, id: String)
  case listFollowers(account: AccountID, id: String)
  case listSuggestions(account: AccountID, id: String)
  case listDiscovery(account: AccountID, owner: String)
  case userLists(account: AccountID, userID: String, section: UserListsSection)
  case community(account: AccountID, id: String, sort: CommunityTimelineSort = .latest)
  case communities(account: AccountID, owner: String)
  case communityMedia(account: AccountID, id: String)
  case communityMembers(account: AccountID, id: String, moderatorsOnly: Bool = false)
  case communitySearch(
    account: AccountID, id: String, filter: String, sort: CommunityTimelineSort = .latest)
  case communitiesFeed(account: AccountID, owner: String, sort: CommunityFeedSort = .recent)
  case communitiesExplore(account: AccountID, owner: String, topic: String? = nil)
  case communityDiscovery(account: AccountID, owner: String)
  case communityTopics(account: AccountID, owner: String)
  case pinned(account: AccountID)
  case pinnable(account: AccountID)
  case topic(account: AccountID, id: String)
  case search(account: AccountID, filter: String, child: SearchChildFilter? = nil)
  case likes(account: AccountID, userID: String)
  case relationshipDirectory(
    account: AccountID, owner: String, section: RelationshipDirectorySection)
  case postInteractions(account: AccountID, postID: String, section: PostInteractionsSection)
  case editHistory(account: AccountID, postID: String)
  case hiddenReplies(account: AccountID, postID: String)
  case explore(account: AccountID)
  case exploreSegment(account: AccountID, id: String, timelineID: String)
  case newsStory(account: AccountID, trendID: String, timelineID: String)
  case connectPeople(account: AccountID, section: ConnectPeopleSection? = nil)
  case custom(account: AccountID, owner: CustomTimelineOwner)

  public static func custom(account: AccountID, sourceID: UUID) -> TimelineQuery {
    .custom(account: account, owner: CustomTimelineOwner(sourceID: sourceID))
  }

  /// Parses an untyped `QueryIdentity` into its strongly-typed `TimelineQuery` counterpart.
  /// Returns `nil` for single-entity lookups (see `EntityLookup.init?(_:)`) or invalid shapes.
  /// Every accepted `QueryIdentity` round-trips bit-for-bit via `cacheKey`.
  public init?(_ query: QueryIdentity) {
    guard query.version == 1, query.topic == nil else { return nil }
    let nonEmptyOwner = query.owner.flatMap { $0.isEmpty ? nil : $0 }
    if !query.excludedTopicIDs.isEmpty {
      guard query.timeline == .home, query.owner == nil, query.child == nil, query.filter.isEmpty,
        let sort = HomeTimelineSort(rawValue: query.sort), sort == .ranked
      else { return nil }
      self = .home(account: query.account, sort: .ranked, excludedTopicIDs: query.excludedTopicIDs)
      return
    }
    switch query.timeline {
    case .home:
      guard query.owner == nil, query.child == nil, query.filter.isEmpty else { return nil }
      if query.sort == FollowingTimelineOrder.popular.rawValue {
        self = .followingPopular(account: query.account)
        return
      }
      guard let sort = HomeTimelineSort(rawValue: query.sort) else { return nil }
      self = .home(account: query.account, sort: sort, excludedTopicIDs: [])
    case .post:
      guard let id = nonEmptyOwner, query.child == nil, query.filter.isEmpty else { return nil }
      if query.sort == "latest" {
        self = .post(
          account: query.account, id: PostIdentity(postID: id), sort: .relevance,
          legacyExplicitRelevanceKey: false)
      } else if query.sort == ReplySort.relevance.rawValue {
        self = .post(
          account: query.account, id: PostIdentity(postID: id), sort: .relevance,
          legacyExplicitRelevanceKey: true)
      } else if let parsed = ReplySort(rawValue: query.sort) {
        self = .post(
          account: query.account, id: PostIdentity(postID: id), sort: parsed,
          legacyExplicitRelevanceKey: false)
      } else {
        return nil
      }
    case .user:
      guard let id = nonEmptyOwner, query.sort == "latest" else { return nil }
      let section: UserProfileSection?
      if let raw = query.child {
        guard let parsed = UserProfileSection(rawValue: raw) else { return nil }
        section = parsed
      } else {
        section = nil
      }
      self = .userByID(
        account: query.account, user: UserIdentity(userID: id), section: section,
        filter: query.filter)
    case .userName:
      guard let username = nonEmptyOwner, query.sort == "latest" else { return nil }
      let section: UserProfileSection?
      if let raw = query.child {
        guard let parsed = UserProfileSection(rawValue: raw) else { return nil }
        section = parsed
      } else {
        section = nil
      }
      self = .userByUsername(
        account: query.account, username: username, section: section, filter: query.filter)
    case .userPosts:
      guard query.sort == "latest", query.owner == nil || nonEmptyOwner != nil,
        let kind = UserPostsKind(child: query.child, filter: query.filter)
      else { return nil }
      self = .userPosts(account: query.account, owner: nonEmptyOwner, kind: kind)
    case .userDirectory:
      guard let userID = nonEmptyOwner, let raw = query.child,
        let section = UserDirectorySection(rawValue: raw), query.filter.isEmpty,
        query.sort == "latest"
      else { return nil }
      self = .userDirectory(account: query.account, userID: userID, section: section)
    case .bookmarks:
      guard query.owner == nil, query.sort == "latest" else { return nil }
      if query.child == "search" {
        guard !query.filter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
          return nil
        }
        self = .bookmarks(account: query.account, searchFilter: query.filter)
      } else if query.child == nil, query.filter.isEmpty {
        self = .bookmarks(account: query.account, searchFilter: nil)
      } else {
        return nil
      }
    case .notifications:
      guard query.owner == nil, query.filter.isEmpty, query.sort == "latest" else { return nil }
      if query.child == nil {
        self = .notifications(account: query.account, tab: .all)
      } else if query.child == NotificationTab.mentions.rawValue {
        self = .notifications(account: query.account, tab: .mentions)
      } else {
        return nil
      }
    case .lists:
      guard query.child == nil, query.sort == "latest", query.filter.isEmpty,
        query.owner == nil || nonEmptyOwner != nil
      else { return nil }
      self = .lists(account: query.account, owner: nonEmptyOwner)
    case .list:
      guard let id = nonEmptyOwner, query.child == nil, query.sort == "latest",
        query.filter.isEmpty
      else { return nil }
      self = .list(account: query.account, id: id)
    case .listMembers:
      guard let id = nonEmptyOwner, query.child == nil, query.sort == "latest",
        query.filter.isEmpty
      else { return nil }
      self = .listMembers(account: query.account, id: id)
    case .listFollowers:
      guard let id = nonEmptyOwner, query.child == nil, query.sort == "latest",
        query.filter.isEmpty
      else { return nil }
      self = .listFollowers(account: query.account, id: id)
    case .listSuggestions:
      guard let id = nonEmptyOwner, query.child == nil, query.sort == "latest",
        query.filter.isEmpty
      else { return nil }
      self = .listSuggestions(account: query.account, id: id)
    case .listDiscovery:
      guard let owner = nonEmptyOwner, query.child == nil, query.sort == "latest",
        query.filter.isEmpty
      else { return nil }
      self = .listDiscovery(account: query.account, owner: owner)
    case .userLists:
      guard let userID = nonEmptyOwner, let raw = query.child,
        let section = UserListsSection(rawValue: raw), query.sort == "latest", query.filter.isEmpty
      else { return nil }
      self = .userLists(account: query.account, userID: userID, section: section)
    case .community:
      guard let id = nonEmptyOwner, query.child == nil, query.filter.isEmpty,
        let sort = CommunityTimelineSort(rawValue: query.sort)
      else { return nil }
      self = .community(account: query.account, id: id, sort: sort)
    case .communities:
      guard let owner = nonEmptyOwner, query.child == nil, query.sort == "latest",
        query.filter.isEmpty
      else { return nil }
      self = .communities(account: query.account, owner: owner)
    case .communityMedia:
      guard let id = nonEmptyOwner, query.child == nil, query.sort == "latest",
        query.filter.isEmpty
      else { return nil }
      self = .communityMedia(account: query.account, id: id)
    case .communityMembers:
      guard let id = nonEmptyOwner, query.filter.isEmpty, query.sort == "latest",
        query.child == nil || query.child == "moderators"
      else { return nil }
      self = .communityMembers(
        account: query.account, id: id, moderatorsOnly: query.child == "moderators")
    case .communitySearch:
      guard let id = nonEmptyOwner, query.child == nil,
        let sort = CommunityTimelineSort(rawValue: query.sort)
      else { return nil }
      self = .communitySearch(account: query.account, id: id, filter: query.filter, sort: sort)
    case .communitiesFeed:
      guard let owner = nonEmptyOwner, query.child == nil, query.filter.isEmpty,
        let sort = CommunityFeedSort(rawValue: query.sort)
      else { return nil }
      self = .communitiesFeed(account: query.account, owner: owner, sort: sort)
    case .communitiesExplore:
      guard let owner = nonEmptyOwner, query.sort == "latest", query.filter.isEmpty else {
        return nil
      }
      self = .communitiesExplore(account: query.account, owner: owner, topic: query.child)
    case .communityDiscovery:
      guard let owner = nonEmptyOwner, query.child == nil, query.sort == "latest",
        query.filter.isEmpty
      else { return nil }
      self = .communityDiscovery(account: query.account, owner: owner)
    case .communityTopics:
      guard let owner = nonEmptyOwner, query.child == nil, query.sort == "latest",
        query.filter.isEmpty
      else { return nil }
      self = .communityTopics(account: query.account, owner: owner)
    case .pinned:
      guard query.owner == nil, query.child == nil, query.sort == "latest", query.filter.isEmpty
      else { return nil }
      self = .pinned(account: query.account)
    case .pinnable:
      guard query.owner == nil, query.child == nil, query.sort == "latest", query.filter.isEmpty
      else { return nil }
      self = .pinnable(account: query.account)
    case .topic:
      guard let id = nonEmptyOwner, query.child == nil, query.sort == "latest",
        query.filter.isEmpty
      else { return nil }
      self = .topic(account: query.account, id: id)
    case .search:
      guard query.owner == nil, query.sort == "latest" else { return nil }
      let child: SearchChildFilter?
      if let raw = query.child {
        guard let parsed = SearchChildFilter(rawValue: raw) else { return nil }
        child = parsed
      } else {
        child = nil
      }
      self = .search(account: query.account, filter: query.filter, child: child)
    case .likes:
      guard let userID = nonEmptyOwner, query.child == nil, query.sort == "latest",
        query.filter.isEmpty
      else { return nil }
      self = .likes(account: query.account, userID: userID)
    case .relationshipDirectory:
      guard let owner = nonEmptyOwner, query.filter.isEmpty, query.sort == "latest",
        let raw = query.child, let section = RelationshipDirectorySection(rawValue: raw)
      else { return nil }
      self = .relationshipDirectory(account: query.account, owner: owner, section: section)
    case .postInteractions:
      guard let postID = nonEmptyOwner, let raw = query.child,
        let section = PostInteractionsSection(rawValue: raw), query.filter.isEmpty,
        query.sort == "latest"
      else { return nil }
      self = .postInteractions(account: query.account, postID: postID, section: section)
    case .editHistory:
      guard let postID = nonEmptyOwner, query.child == nil, query.sort == "latest",
        query.filter.isEmpty
      else { return nil }
      self = .editHistory(account: query.account, postID: postID)
    case .hiddenReplies:
      guard let postID = nonEmptyOwner, query.child == nil, query.sort == "latest",
        query.filter.isEmpty
      else { return nil }
      self = .hiddenReplies(account: query.account, postID: postID)
    case .explore:
      guard query.owner == nil, query.child == nil, query.sort == "latest", query.filter.isEmpty
      else { return nil }
      self = .explore(account: query.account)
    case .exploreSegment:
      guard let id = nonEmptyOwner, let timelineID = query.child, !timelineID.isEmpty,
        query.sort == "latest", query.filter.isEmpty
      else { return nil }
      self = .exploreSegment(account: query.account, id: id, timelineID: timelineID)
    case .newsStory:
      guard let trendID = nonEmptyOwner, let timelineID = query.child, !timelineID.isEmpty,
        query.sort == "latest", query.filter.isEmpty
      else { return nil }
      self = .newsStory(account: query.account, trendID: trendID, timelineID: timelineID)
    case .connectPeople:
      guard query.owner == nil, query.sort == "latest", query.filter.isEmpty else { return nil }
      let section: ConnectPeopleSection?
      if let raw = query.child {
        guard let parsed = ConnectPeopleSection(rawValue: raw) else { return nil }
        section = parsed
      } else {
        section = nil
      }
      self = .connectPeople(account: query.account, section: section)
    case .custom:
      guard query.child == nil, query.sort == "latest", query.filter.isEmpty,
        let raw = nonEmptyOwner, let owner = CustomTimelineOwner(rawValue: raw)
      else { return nil }
      self = .custom(account: query.account, owner: owner)
    case .userLookup, .userLookupID, .listHeader, .communityHeader, .replyCapabilities, .card:
      return nil
    }
  }

  /// Derives the canonical `QueryIdentity` preserving existing disk-cache keys bit-for-bit.
  public var cacheKey: QueryIdentity {
    switch self {
    case .home(let account, let sort, let excludedTopicIDs):
      QueryIdentity(
        account: account, timeline: .home, sort: sort.rawValue, excludedTopicIDs: excludedTopicIDs)
    case .followingPopular(let account):
      QueryIdentity(
        account: account, timeline: .home, sort: FollowingTimelineOrder.popular.rawValue)
    case .post(let account, let id, let sort, let legacyExplicitRelevanceKey):
      QueryIdentity(
        account: account, timeline: .post, owner: id.postID,
        sort: legacyExplicitRelevanceKey && sort == .relevance
          ? ReplySort.relevance.rawValue : sort.queryValue)
    case .userByID(let account, let user, let section, let filter):
      QueryIdentity(
        account: account, timeline: .user, owner: user.userID, child: section?.rawValue,
        filter: filter)
    case .userByUsername(let account, let username, let section, let filter):
      QueryIdentity(
        account: account, timeline: .userName, owner: username, child: section?.rawValue,
        filter: filter)
    case .userPosts(let account, let owner, let kind):
      QueryIdentity(
        account: account, timeline: .userPosts, owner: owner, child: kind.child,
        filter: kind.filter)
    case .userDirectory(let account, let userID, let section):
      QueryIdentity(
        account: account, timeline: .userDirectory, owner: userID, child: section.rawValue)
    case .bookmarks(let account, let searchFilter):
      if let searchFilter {
        QueryIdentity(account: account, timeline: .bookmarks, child: "search", filter: searchFilter)
      } else {
        QueryIdentity(account: account, timeline: .bookmarks)
      }
    case .notifications(let account, let tab):
      QueryIdentity(account: account, timeline: .notifications, child: tab.queryChild)
    case .lists(let account, let owner):
      QueryIdentity(account: account, timeline: .lists, owner: owner)
    case .list(let account, let id):
      QueryIdentity(account: account, timeline: .list, owner: id)
    case .listMembers(let account, let id):
      QueryIdentity(account: account, timeline: .listMembers, owner: id)
    case .listFollowers(let account, let id):
      QueryIdentity(account: account, timeline: .listFollowers, owner: id)
    case .listSuggestions(let account, let id):
      QueryIdentity(account: account, timeline: .listSuggestions, owner: id)
    case .listDiscovery(let account, let owner):
      QueryIdentity(account: account, timeline: .listDiscovery, owner: owner)
    case .userLists(let account, let userID, let section):
      QueryIdentity(account: account, timeline: .userLists, owner: userID, child: section.rawValue)
    case .community(let account, let id, let sort):
      QueryIdentity(account: account, timeline: .community, owner: id, sort: sort.rawValue)
    case .communities(let account, let owner):
      QueryIdentity(account: account, timeline: .communities, owner: owner)
    case .communityMedia(let account, let id):
      QueryIdentity(account: account, timeline: .communityMedia, owner: id)
    case .communityMembers(let account, let id, let moderatorsOnly):
      QueryIdentity(
        account: account, timeline: .communityMembers, owner: id,
        child: moderatorsOnly ? "moderators" : nil)
    case .communitySearch(let account, let id, let filter, let sort):
      QueryIdentity(
        account: account, timeline: .communitySearch, owner: id, sort: sort.rawValue,
        filter: filter)
    case .communitiesFeed(let account, let owner, let sort):
      QueryIdentity(
        account: account, timeline: .communitiesFeed, owner: owner, sort: sort.rawValue)
    case .communitiesExplore(let account, let owner, let topic):
      QueryIdentity(account: account, timeline: .communitiesExplore, owner: owner, child: topic)
    case .communityDiscovery(let account, let owner):
      QueryIdentity(account: account, timeline: .communityDiscovery, owner: owner)
    case .communityTopics(let account, let owner):
      QueryIdentity(account: account, timeline: .communityTopics, owner: owner)
    case .pinned(let account):
      QueryIdentity(account: account, timeline: .pinned)
    case .pinnable(let account):
      QueryIdentity(account: account, timeline: .pinnable)
    case .topic(let account, let id):
      QueryIdentity(account: account, timeline: .topic, owner: id)
    case .search(let account, let filter, let child):
      QueryIdentity(
        account: account, timeline: .search, child: child?.rawValue, filter: filter)
    case .likes(let account, let userID):
      QueryIdentity(account: account, timeline: .likes, owner: userID)
    case .relationshipDirectory(let account, let owner, let section):
      QueryIdentity(
        account: account, timeline: .relationshipDirectory, owner: owner, child: section.rawValue)
    case .postInteractions(let account, let postID, let section):
      QueryIdentity(
        account: account, timeline: .postInteractions, owner: postID, child: section.rawValue)
    case .editHistory(let account, let postID):
      QueryIdentity(account: account, timeline: .editHistory, owner: postID)
    case .hiddenReplies(let account, let postID):
      QueryIdentity(account: account, timeline: .hiddenReplies, owner: postID)
    case .explore(let account):
      QueryIdentity(account: account, timeline: .explore)
    case .exploreSegment(let account, let id, let timelineID):
      QueryIdentity(account: account, timeline: .exploreSegment, owner: id, child: timelineID)
    case .newsStory(let account, let trendID, let timelineID):
      QueryIdentity(account: account, timeline: .newsStory, owner: trendID, child: timelineID)
    case .connectPeople(let account, let section):
      QueryIdentity(account: account, timeline: .connectPeople, child: section?.rawValue)
    case .custom(let account, let owner):
      QueryIdentity(account: account, timeline: .custom, owner: owner.rawValue)
    }
  }
}

extension QueryIdentity {
  /// Following in X's popular order. X ranks every page, so Roost keeps the order as received:
  /// a refresh replaces the list from the top and a further page only extends the ranking that
  /// produced it. Nothing assumes its posts are newest first.
  public nonisolated var isFollowingPopular: Bool {
    timeline == .home && sort == FollowingTimelineOrder.popular.rawValue
  }

  /// Pure media-list queries deliver posts inside one `TimelineTimelineModule` (and append via
  /// `TimelineAddToModule`). Flattening them keeps visibility, exposure, translation, prefetch,
  /// inline playback, anchors, deduplication, trimming, and native cell eligibility per post.
  public nonisolated var flattensMediaModules: Bool {
    switch timeline {
    case .search:
      child == SearchChildFilter.image.rawValue || child == SearchChildFilter.video.rawValue
    case .user, .userName, .userPosts:
      child == UserProfileSection.media.rawValue
    case .communityMedia:
      true
    default:
      false
    }
  }
}
