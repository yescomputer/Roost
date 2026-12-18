public import Foundation
public import RoostIdentity
public import RoostText

public enum LoadDirection: Hashable, Sendable, Codable {
  case refresh, prepend, append
  case middle(String)
  case module(String)
}
public enum CursorPosition: Hashable, Sendable, Codable {
  case top, bottom
  case gap(String)
  case showMore(String)
  case unknown(String)
}
public struct TimelineCursor: Sendable, Equatable, Codable {
  public let token: String
  public let context: String?
  public init(token: String, context: String? = nil) {
    self.token = token
    self.context = context
  }
}

public struct RepostContext: Sendable, Equatable, Codable {
  public let outerPost: PostIdentity
  public let actor: UserIdentity?
  public let original: PostReference
  public init(outerPost: PostIdentity, actor: UserIdentity?, original: PostReference) {
    self.outerPost = outerPost
    self.actor = actor
    self.original = original
  }
}

public struct TimelineNotification: Sendable, Equatable, Codable {
  public let id: String?
  public let icon: String?
  public let message: TextDocument?
  public let targets: [PostReference]
  public var actors: [UserIdentity]? = nil
  public var createdAt: Date? = nil
  public var url: URL? = nil
  public init(
    id: String?, icon: String?, message: TextDocument?, targets: [PostReference],
    actors: [UserIdentity]? = nil, createdAt: Date? = nil, url: URL? = nil
  ) {
    self.id = id
    self.icon = icon
    self.message = message
    self.targets = targets
    self.actors = actors
    self.createdAt = createdAt
    self.url = url
  }
}

/// A list shown as a timeline item. The ID stays opaque; privacy and counts stay unknown unless
/// the response states them.
public struct ListSummary: Sendable, Equatable, Codable {
  public let id: String
  public let name: String
  public let description: String?
  public let isPrivate: Bool?
  public let memberCount: Int?
  public let ownerUsername: String?
  /// Stable owner identity, when supplied; a display username does not establish ownership.
  public let ownerID: String?
  /// How many accounts follow the list.
  public let subscriberCount: Int?
  /// Whether the signed-in account follows the list, when X says.
  public let following: Bool?
  /// Whether the user a read asked about is on the list (only the account's own lists, from
  /// Add/remove from Lists); absent everywhere else.
  public let isMember: Bool?
  public init(
    id: String, name: String, description: String? = nil, isPrivate: Bool? = nil,
    memberCount: Int? = nil, ownerUsername: String? = nil, subscriberCount: Int? = nil,
    following: Bool? = nil, ownerID: String? = nil, isMember: Bool? = nil
  ) {
    self.id = id
    self.name = name
    self.description = description
    self.isPrivate = isPrivate
    self.memberCount = memberCount
    self.ownerUsername = ownerUsername
    self.ownerID = ownerID
    self.subscriberCount = subscriberCount
    self.following = following
    self.isMember = isMember
  }

  /// This summary with another read's answer about the asked user, which a later summary of
  /// the same list (from an edit, say) does not carry.
  public func keepingMembership(of earlier: ListSummary) -> ListSummary {
    ListSummary(
      id: id, name: name, description: description, isPrivate: isPrivate,
      memberCount: memberCount, ownerUsername: ownerUsername, subscriberCount: subscriberCount,
      following: following, ownerID: ownerID, isMember: isMember ?? earlier.isMember)
  }
}

/// A community shown as an item, for example a pinned timeline. The viewer role and the join
/// policy stay raw; the description and rules appear only where X sends them (its own page).
public enum CommunityMembershipStatus: String, Sendable, Equatable, Codable {
  case nonMember, requestRequired, requestPending, member
}

public struct CommunitySummary: Sendable, Equatable, Codable {
  public let id: String
  public let name: String
  public let memberCount: Int?
  public let role: String?
  public let description: String?
  public let rules: [CommunityRule]?
  public let joinPolicy: String?
  public let joinActionType: String?
  public let joinActionReason: String?
  public let question: String?
  /// When the community was created and the creator's username, from its own page's read.
  public let createdAt: Date?
  public let creatorUsername: String?
  /// The community's own banner picture (`custom_banner_media`). X's preset default banner is
  /// not kept, as a list's is not.
  public let banner: URL?
  public init(
    id: String, name: String, memberCount: Int? = nil, role: String? = nil,
    description: String? = nil, rules: [CommunityRule]? = nil, joinPolicy: String? = nil,
    joinActionType: String? = nil, joinActionReason: String? = nil, question: String? = nil,
    createdAt: Date? = nil, creatorUsername: String? = nil, banner: URL? = nil
  ) {
    self.id = id
    self.name = name
    self.memberCount = memberCount
    self.role = role
    self.description = description
    self.rules = rules
    self.joinPolicy = joinPolicy
    self.joinActionType = joinActionType
    self.joinActionReason = joinActionReason
    self.question = question
    self.createdAt = createdAt
    self.creatorUsername = creatorUsername
    self.banner = banner
  }

  /// Approval state comes only from the observed action result, never moderation state.
  /// Older cached restricted communities without this evidence remain unknown.
  public var membershipStatus: CommunityMembershipStatus? {
    if role == "Member" { return .member }
    guard role == "NonMember" else { return nil }
    if joinPolicy == "Open" { return .nonMember }
    guard joinPolicy == "RestrictedJoinRequestsRequireModeratorApproval",
      joinActionType == "CommunityJoinActionUnavailable"
    else { return nil }
    switch joinActionReason {
    case "ViewerRequestRequired": return .requestRequired
    case "ViewerRequestPending": return .requestPending
    default: return nil
    }
  }
}

/// One of a community's rules, as its moderators wrote it.
public struct CommunityRule: Sendable, Equatable, Codable {
  public let name: String
  public let description: String?
  public init(name: String, description: String? = nil) {
    self.name = name
    self.description = description
  }
}

/// A server-defined Home topic. Its tag is an opaque identity, not a search phrase.
public struct TopicTimelineSummary: Sendable, Equatable, Codable {
  public let id: String
  public let name: String
  public let tabLabel: String
  public let iconName: String?
  public init(id: String, name: String, tabLabel: String? = nil, iconName: String? = nil) {
    self.id = id
    self.name = name
    self.tabLabel = tabLabel ?? name
    self.iconName = iconName
  }
}

public enum TimelineItemContent: Sendable, Equatable, Codable {
  case post(PostReference, repost: RepostContext?)
  case user(UserIdentity)
  case list(ListSummary)
  case community(CommunitySummary)
  case topic(TopicTimelineSummary)
  case cursor(CursorPosition, TimelineCursor)
  case notification(TimelineNotification)
  case label(String)
  case trend(ExploreTrend)
  /// A non-post web card, such as the profile's setup prompts.
  case tile(title: String, link: URL?)
  case unknown(rawType: String, link: URL?)
}

public struct TimelineModuleItem: Sendable, Equatable, Codable, Identifiable {
  public let id: String
  public let content: TimelineItemContent
  public var feedback: TimelineFeedback? = nil
  private enum CodingKeys: String, CodingKey { case id, content }
  public init(id: String, content: TimelineItemContent, feedback: TimelineFeedback? = nil) {
    self.id = id
    self.content = content
    self.feedback = feedback
  }
}

public enum TimelineEntryContent: Sendable, Equatable, Codable {
  case item(TimelineItemContent)
  case module([TimelineModuleItem])
}

public enum TimelineModulePurpose: String, Sendable, Equatable, Codable {
  case followRecommendation
}

public struct TimelineEntry: Sendable, Equatable, Codable, Identifiable {
  public let id: EntryIdentity
  public let sortIndex: String
  public var content: TimelineEntryContent
  public var pinned: Bool
  public var purpose: TimelineModulePurpose?
  public var feedback: TimelineFeedback? = nil
  public var moduleTitle: String? = nil
  public var connectsPeople: Bool? = nil
  private enum CodingKeys: String, CodingKey {
    case id, sortIndex, content, pinned, purpose, moduleTitle, connectsPeople
  }
  public init(
    id: EntryIdentity, sortIndex: String, content: TimelineEntryContent, pinned: Bool = false,
    purpose: TimelineModulePurpose? = nil, feedback: TimelineFeedback? = nil
  ) {
    self.id = id
    self.sortIndex = sortIndex
    self.content = content
    self.pinned = pinned
    self.purpose = purpose
    self.feedback = feedback
  }
  public var occurrences: [OccurrenceIdentity] {
    let items: [(String?, TimelineItemContent)]
    switch content {
    case .item(let item): items = [(nil, item)]
    case .module(let children): items = children.map { ($0.id, $0.content) }
    }
    return items.compactMap { child, item in
      guard case .post(let reference, let repost) = item,
        let post = (repost?.original ?? reference).identity
      else { return nil }
      return OccurrenceIdentity(entry: id, post: post, sortIndex: sortIndex, childID: child)
    }
  }
}

public enum TimelineInstruction: Sendable, Equatable, Codable {
  case add([TimelineEntry])
  case remove([String])
  case replace(String, TimelineEntry)
  case pin(TimelineEntry)
  case addToModule(String, [TimelineModuleItem], prepend: Bool)
  case terminate(LoadDirection)
  case clear
  case clearUnread
  /// Applies to the entries present when the instruction runs, rather than future pages.
  case markUnreadGreaterThan(String)
  /// An unread instruction whose boundary cannot be interpreted safely.
  case unreadUnavailable
  case alert(String)
  case unknown(String)
}

public struct TimelinePatch: Sendable, Equatable, Codable {
  public let query: QueryIdentity
  public let direction: LoadDirection
  public let instructions: [TimelineInstruction]
  public let cursors: [CursorPosition: FieldInput<TimelineCursor>]
  public init(
    query: QueryIdentity, direction: LoadDirection, instructions: [TimelineInstruction],
    cursors: [CursorPosition: FieldInput<TimelineCursor>] = [:]
  ) {
    self.query = query
    self.direction = direction
    self.instructions = instructions
    self.cursors = cursors
  }
}

public struct NormalizedBatch: Sendable, Equatable, Codable {
  /// In-memory provenance only; cached data never becomes a new remote observation.
  public var requestObservation: RequestObservation? = nil
  /// Read-only discovery used by the composite source; never a cached capability.
  public var exploreOverview: ExploreOverview? = nil
  public var exploreStory: ExploreStory? = nil
  private enum CodingKeys: String, CodingKey { case entities, patch, issues }
  public let entities: EntityDelta
  public let patch: TimelinePatch
  public let issues: [DecodeIssue]
  public init(entities: EntityDelta, patch: TimelinePatch, issues: [DecodeIssue]) {
    self.entities = entities
    self.patch = patch
    self.issues = issues
  }
}
