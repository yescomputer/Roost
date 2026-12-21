public import Foundation
public import RoostIdentity

public struct PostRecord: Sendable, Equatable, Codable, Identifiable {
  public let id: PostIdentity
  public var contentRevision: UInt64 = 0
  public var author: UserIdentity?
  public var content: PostContent?
  public var articlePreview: ArticlePreview?
  public var communityNote: CommunityNoteReading?
  public var card: PostCard?
  public var createdAt: Date?
  public var source: String?
  public var counts: [PostCount: Int] = [:]
  public var media: [Media]?
  public var quote: PostReference?
  public var repost: PostReference?
  public var replyTo: PostIdentity?
  public var replyAuthor: UserIdentity?
  public var conversation: PostIdentity?
  public var translatable: Bool?
  /// X's translation of the current text; dropped when the text changes without a new one.
  public var translation: PostTranslation?
  /// Optional source language code reported by X (`legacy.lang`).
  public var language: String?
  /// The account's content declarations; nil when no read stated them.
  public var disclosure: ContentDisclosure?
  /// The confirmed media content warning, when a complete wrapped post stated one.
  public var mediaWarning: PostMediaWarning?
  public var possiblySensitive: Bool?
  public var editHistory: PostEditHistory?
  public init(id: PostIdentity) { self.id = id }

  /// A repost may repeat the original body/media on the wire. Keep only the independent
  /// event's identity, actor, time and relation when its original was confirmed deleted.
  func withoutRepostedContent() -> PostRecord {
    var record = PostRecord(id: id)
    record.contentRevision = contentRevision
    record.author = author
    record.createdAt = createdAt
    record.repost = repost
    return record
  }
}

public struct UserRecord: Sendable, Equatable, Codable, Identifiable {
  public let id: UserIdentity
  public var contentRevision: UInt64 = 0
  public var fetchedAt: Date?
  public var name: String?
  public var username: String?
  public var avatarURL: URL?
  public var bio: String?
  public var bannerURL: URL?
  public var location: String?
  public var website: URL?
  public var joinedAt: Date?
  public var protected: Bool?
  public var verified: Bool?
  public var workExperience: [UserWorkExperience]?
  /// Distinguishes a confirmed removal from fields absent in an older or partial archive.
  public var knownProfileDetails: Set<String>?
  public var followers: Int?
  public var following: Int?
  public var posts: Int?
  public var visibility: UserVisibility?
  public init(id: UserIdentity) { self.id = id }
}

public struct ViewerState: Sendable, Equatable, Codable {
  public let account: AccountID
  public var revision: UInt64 = 0
  public var fields: [PostViewerField: Bool] = [:]
  public var visibility: PostVisibility?
  public var conversationMuted: Bool?
  public init(account: AccountID) { self.account = account }
}

public struct UserRelationship: Sendable, Equatable, Codable {
  public let account: AccountID
  public let user: UserIdentity
  public var revision: UInt64 = 0
  public var fetchedAt: Date?
  public var fields: [RelationshipField: Bool] = [:]
  public init(account: AccountID, user: UserIdentity) {
    self.account = account
    self.user = user
  }
}

/// Revisions are comparable only within one live entity store, never across app launches.
public struct PostProjectionVersion: Sendable, Equatable, Codable {
  public let store: UUID
  public let revision: UInt64
  public init(store: UUID, revision: UInt64) {
    self.store = store
    self.revision = revision
  }
}

public struct PostProjection: Sendable, Equatable, Codable {
  public let post: PostRecord
  public let viewer: ViewerState
  /// Optional for existing v1 archives, whose local revision has no comparable origin.
  public let version: PostProjectionVersion?
  /// Shared request clock and initiation sequence; absent for unordered cached values.
  public var conversationMuteReadVersion: PostProjectionVersion? = nil
  public var revision: UInt64 { max(post.contentRevision, viewer.revision) }
  public init(post: PostRecord, viewer: ViewerState, version: PostProjectionVersion? = nil) {
    self.post = post
    self.viewer = viewer
    self.version = version
  }

  /// A locally confirmed deletion keeps identity and revision, without saving its old body,
  /// media, card, translation or interaction fields in another page's offline copy.
  public func deleted() -> PostProjection {
    var record = PostRecord(id: post.id)
    record.contentRevision = post.contentRevision
    var state = ViewerState(account: viewer.account)
    state.revision = revision
    state.visibility = .unavailable("deleted")
    return PostProjection(post: record, viewer: state, version: version)
  }
}

public struct ViewportAnchor: Sendable, Equatable, Codable {
  public let entryID: String
  public let offset: Double
  public init(entryID: String, offset: Double) {
    self.entryID = entryID
    self.offset = offset
  }
}
public enum ViewportEffect: Sendable, Equatable {
  case none
  case preserve(ViewportAnchor)
  case fallback(ViewportAnchor?)
}
public enum TimelineFailure: String, Sendable, Codable {
  case transport, decoding, unavailable, cancelled, superseded, verification
  /// The device had no usable network path, or no name resolution on it. Nothing about the
  /// account changed; the page reads again once the path changes.
  case offline
  /// Local request pacing stopped this attempt before dispatch.
  case localThrottle
  /// A remote request limit; distinct from local pacing and a transport failure.
  case rateLimited
  /// Authentication or an explicit account restriction, without claiming a 403 is a bad login.
  case accountAccess
}
public enum DirectionLoadState: Sendable, Equatable {
  case idle
  case loading(UUID)
  case failed(TimelineFailure)
  case exhausted
}

public struct TimelineBinding: Sendable, Hashable {
  public let slotID: UUID
  public let identity: UUID
  public let query: QueryIdentity
  public let account: AccountRef
}
public struct TimelineLoadTicket: Sendable, Equatable {
  public let binding: TimelineBinding
  public let requestID: UUID
  public let startedAt: ContinuousClock.Instant
  public let generation: UInt64
  public let order: UInt64
  public let conversationMuteObservation: RequestObservation
  public var readNotBefore: ContinuousClock.Instant? = nil
  public let direction: LoadDirection
  public let cursor: TimelineCursor?
  let target: TimelineEntry?
  /// A requested window jump is committed atomically; failed reads keep the current body.
  public let windowCheckpoint: TimelineWindowCheckpoint?
  /// Whether this refresh requested the latest full first page and resets the reading anchor.
  public let showLatest: Bool
  /// Whether this refresh omitted the Top cursor to request a full first page.
  let replacesWindow: Bool
}

/// Evidence of the latest remote read, deliberately absent from persisted snapshots.
public struct TimelineReadReceipt: Sendable, Equatable {
  public let startedAt: ContinuousClock.Instant
  public let issues: [DecodeIssue]
  public let showLatest: Bool
  public let windowNavigation: Bool
  public init(
    startedAt: ContinuousClock.Instant, issues: [DecodeIssue], showLatest: Bool = false,
    windowNavigation: Bool = false
  ) {
    self.showLatest = showLatest
    self.windowNavigation = windowNavigation
    self.startedAt = startedAt
    self.issues = issues
  }
}

public struct TimelineState: Sendable, Equatable {
  public let query: QueryIdentity
  public var generation: UInt64 = 0
  public var revision: UInt64 = 0
  public var entries: [TimelineEntry] = []
  public var windowCheckpoints: [TimelineWindowCheckpoint] = []
  public var earlierWindow: TimelineWindowCheckpoint?
  public var laterWindow: TimelineWindowCheckpoint?
  /// Local omissions between retained context and the moving window, keyed by child identity.
  public var windowGaps: [String: Set<String>] = [:]
  public var windowWasTrimmed = false
  /// Server-confirmed state for current entries only. Missing entries remain unknown.
  public var unreadEntries: [String: Bool] = [:]
  public var cursors: [CursorPosition: TimelineCursor] = [:]
  public var loads: [LoadDirection: DirectionLoadState] = [:]
  public var viewport: ViewportAnchor?
  public var effect: ViewportEffect = .none
  public var alert: String?
  /// Freshness of the first page, persisted across pagination and cache replay.
  public var fetchedAt: Date?
  public var lastRead: TimelineReadReceipt?
  /// A page header is refreshed with the first page, not with later post pagination.
  public var lastRefresh: TimelineReadReceipt?
  public var issues: [DecodeIssue] = []
  var progress: [LoadDirection: CursorProgress] = [:]
  var cursorProgressHistory: [LoadDirection: [CursorProgress]] = [:]
  public internal(set) var noContentPages: [LoadDirection: Int] = [:]
  var viewportObservation: UInt64 = 0
  public init(query: QueryIdentity) { self.query = query }
}
struct CursorProgress: Sendable, Equatable {
  let cursor: TimelineCursor?
  let entries: [(String, String)]
  static func == (lhs: CursorProgress, rhs: CursorProgress) -> Bool {
    lhs.cursor == rhs.cursor && lhs.entries.elementsEqual(rhs.entries, by: ==)
  }
}

/// Single-post like/bookmark write transitioning a slot directly from `previousContentRevision`
/// to the snapshot's `contentRevision` without changing entries, visibility, filters, or the
/// entity reference graph.
package struct TimelinePostInteractionDelta: Sendable, Equatable {
  package let previousContentRevision: UInt64
  package let post: PostIdentity

  package init(previousContentRevision: UInt64, post: PostIdentity) {
    self.previousContentRevision = previousContentRevision
    self.post = post
  }
}

public struct TimelineSnapshot: Sendable {
  public let binding: TimelineBinding
  public let state: TimelineState
  public let posts: [PostIdentity: PostProjection]
  public let users: [UserIdentity: UserRecord]
  /// The account's relationship to each user, where a response stated it.
  public var relationships: [UserIdentity: UserRelationship] = [:]
  /// Retired repost event identities for this account; original posts remain readable.
  public var removedReposts: Set<PostIdentity> = []
  /// Local confirmed deletions are permanent for a post ID and isolated to this account.
  public var deletedPosts: Set<PostIdentity> = []
  public var deletedLists: Set<String> = []
  /// Monotonic per-slot token bumped by `TimelineStore` whenever entries, entities, or tombstones
  /// that affect row projection change, and unchanged on loads-only transitions (`begin`/`fail`).
  /// Zero indicates a manually constructed snapshot whose content revision is untracked.
  public var contentRevision: UInt64 = 0
  /// Set by `TimelineStore` only when this snapshot's `contentRevision` advanced from
  /// `previousContentRevision` via a single like/bookmark interaction on one post.
  package var postInteractionDelta: TimelinePostInteractionDelta? = nil
}
