/// Finite query kinds used by reading and protocol normalization. Raw values preserve the
/// existing disk key and probe representation; arbitrary strings are decoded only at a boundary.
public enum TimelineKind: String, Hashable, Sendable, Codable, CaseIterable, CustomStringConvertible
{
  case home, post, user, bookmarks, notifications, lists, list, community, communities
  case pinned, pinnable, topic, search, likes, card
  case userName = "user-name"
  case userLookup = "user-lookup"
  case userLookupID = "user-lookup-id"
  case userPosts = "user-posts"
  case userDirectory = "user-directory"
  case relationshipDirectory = "relationship-directory"
  case postInteractions = "post-interactions"
  case editHistory = "edit-history"
  case hiddenReplies = "hidden-replies"
  case listHeader = "list-header"
  case listMembers = "list-members"
  /// A list's followers and its owner's suggested people; the owner is the list.
  case listFollowers = "list-followers"
  case listSuggestions = "list-suggestions"
  /// Suggested lists for the signed-in account.
  case listDiscovery = "list-discovery"
  /// Lists related to one user; the child names which (`memberships`, `combined`, `ownerships`).
  case userLists = "user-lists"
  /// A community's media, members (child `moderators` for its moderators) and post search
  /// (filter is the query, sort `top` or `latest`); the owner is the community.
  case communityMedia = "community-media"
  case communityMembers = "community-members"
  case communitySearch = "community-search"
  /// The signed-in account's Communities pages: posts from its communities (sort `recent` or
  /// `trending`), Explore (child is an optional topic), suggested communities and topics.
  case communitiesFeed = "communities-feed"
  case communitiesExplore = "communities-explore"
  case communityDiscovery = "community-discovery"
  case communityTopics = "community-topics"
  case communityHeader = "community-header"
  case replyCapabilities = "reply-capabilities"
  case explore
  case exploreSegment = "explore-segment"
  case newsStory = "news-story"
  case connectPeople = "connect-people"
  case custom

  public var description: String { rawValue }
}
