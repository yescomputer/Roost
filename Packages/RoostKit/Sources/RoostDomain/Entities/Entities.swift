public import Foundation
public import RoostIdentity
public import RoostText

/// Reference to a post that preserves visibility and recursion states (`unavailable`, `tombstone`,
/// `unknown`, `limited`) as explicit domain values rather than collapsing them to `nil`.
public enum PostReference: Sendable, Equatable, Codable {
  case present(PostIdentity)
  case unavailable(PostIdentity?, reason: String?)
  case tombstone(PostIdentity?, text: String?)
  case unknown(PostIdentity?, rawType: String?)
  case limited(PostIdentity?, reason: LimitReason)
  public enum LimitReason: String, Sendable, Codable { case cycle, depth }
  public var identity: PostIdentity? {
    switch self {
    case .present(let id), .unavailable(let id?, _), .tombstone(let id?, _), .unknown(let id?, _),
      .limited(let id?, _):
      id
    default: nil
    }
  }
}

public enum PostCount: String, Sendable, Codable, CaseIterable {
  case likes, reposts, replies, quotes, bookmarks, views
}
public enum PostViewerField: String, Sendable, Codable, CaseIterable {
  case liked, reposted, bookmarked
}
public enum RelationshipField: String, Sendable, Codable, CaseIterable {
  case following, followedBy, muted, blocked, blockedBy, wantsReposts
}
public enum PostVisibility: Sendable, Equatable, Codable {
  case visible
  /// Readable only in a validated edit-history snapshot; interactions stay unavailable.
  case historicalVersion
  case limited(String?)
  case unavailable(String?)
}
public enum UserVisibility: Sendable, Equatable, Codable {
  case visible
  case unavailable(String?)
  case unknown(String)
}
public enum MediaKind: Sendable, Equatable, Codable {
  case image, video, animatedGIF
  case unknown(String)
}
/// Stable remote media key, or a local fallback scoped to one post and slot when the payload
/// omits a remote ID. Temporary fallback identities are read-only and must never be sent in writes.
public enum MediaIdentity: Sendable, Hashable, Codable {
  case remote(String)
  case temporary(post: PostIdentity, position: Int)
}

public struct MediaVariant: Sendable, Equatable, Codable {
  public let url: URL
  public let contentType: String?
  public let bitrate: Int?
  public init(url: URL, contentType: String?, bitrate: Int?) {
    self.url = url
    self.contentType = contentType
    self.bitrate = bitrate
  }
}

public struct Media: Sendable, Equatable, Codable, Identifiable {
  public let id: MediaIdentity
  public let kind: MediaKind
  public let previewURL: URL?
  public let alt: String?
  public let width: Int?
  public let height: Int?
  public let durationMilliseconds: Int?
  public let variants: [MediaVariant]
  /// People the author tagged on this media (`features.all.tags`). Nil is unknown; an empty
  /// array is an explicitly untagged photo. Old cache entries decode as nil.
  public let taggedUsers: [MediaTaggedUser]?
  /// The post and author a Post Video attachment came from. Nil for the author's own media.
  public let sourceVideo: MediaSourceVideo?
  public let allowDownload: Bool?
  public let downloadPermissionIsComplete: Bool?
  public init(
    id: MediaIdentity, kind: MediaKind, previewURL: URL?, alt: String?, width: Int?, height: Int?,
    durationMilliseconds: Int?, variants: [MediaVariant],
    taggedUsers: [MediaTaggedUser]? = nil, sourceVideo: MediaSourceVideo? = nil,
    allowDownload: Bool? = nil, downloadPermissionIsComplete: Bool? = nil
  ) {
    self.id = id
    self.kind = kind
    self.previewURL = previewURL
    self.alt = alt
    self.width = width
    self.height = height
    self.durationMilliseconds = durationMilliseconds
    self.variants = variants
    self.taggedUsers = taggedUsers
    self.sourceVideo = sourceVideo
    self.allowDownload = allowDownload
    self.downloadPermissionIsComplete = downloadPermissionIsComplete
  }
}

/// One person tagged on a photo, as the response stated them. The username is display only;
/// the identity is the user ID.
public struct MediaTaggedUser: Sendable, Equatable, Codable, Identifiable {
  public var id: UserIdentity { user }
  public let user: UserIdentity
  public let name: String?
  public let username: String
  public init?(user: UserIdentity, name: String?, username: String) {
    guard !user.userID.isEmpty, !username.isEmpty, username.count <= 15,
      username.utf8.allSatisfy({
        (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 95
      })
    else { return nil }
    self.user = user
    self.name = name
    self.username = username
  }
}

/// The origin of an attached video that another post published. Identity is the source post and
/// its author; the username is what the response declared for display and navigation.
public struct MediaSourceVideo: Sendable, Equatable, Codable {
  public let post: PostIdentity
  public let author: UserIdentity
  public let username: String?
  public init(post: PostIdentity, author: UserIdentity, username: String?) {
    self.post = post
    self.author = author
    self.username = username
  }
}

public struct ArticlePreview: Sendable, Equatable, Codable {
  public let id: String
  public let title: String?
  public let preview: String?
  public let body: ArticleBody?
  public let readingStatus: ArticleReadingStatus?
  public let fetchedAt: Date?
  public init(
    id: String, title: String?, preview: String?, body: ArticleBody? = nil,
    readingStatus: ArticleReadingStatus? = nil, fetchedAt: Date? = nil
  ) {
    self.id = id
    self.title = title
    self.preview = preview
    self.body = body
    self.readingStatus = readingStatus
    self.fetchedAt = fetchedAt
  }
}

public enum PostContent: Sendable, Equatable, Codable {
  case plain(TextDocument)
  case note(TextDocument)
  case article(ArticlePreview)
  public func hasSameContent(as other: PostContent) -> Bool {
    switch (self, other) {
    case (.plain(let a), .plain(let b)), (.note(let a), .note(let b)): a.hasSameContent(as: b)
    case (.article(let a), .article(let b)): a == b
    default: false
    }
  }
}

/// X's own translation of a post's text into the viewing account's language, as the post's
/// response carried it (`grok_translated_post_with_availability`).
public struct PostTranslation: Sendable, Equatable, Codable {
  public let text: String
  /// Language codes as X sent them, for example "ja" and "en".
  public let sourceLanguage: String?
  public let destinationLanguage: String?
  public init(text: String, sourceLanguage: String?, destinationLanguage: String?) {
    self.text = text
    self.sourceLanguage = sourceLanguage
    self.destinationLanguage = destinationLanguage
  }
}

/// Declared version identities remain distinct posts; this never aliases their text or writes.
public struct PostEditHistory: Sendable, Equatable, Codable {
  public let versions: [PostIdentity]
  public init?(versions: [PostIdentity], containing post: PostIdentity) {
    guard (2...128).contains(versions.count), Set(versions).count == versions.count,
      versions.contains(post),
      versions.allSatisfy({ !$0.postID.isEmpty && $0.postID.utf8.count <= 1024 })
    else { return nil }
    self.versions = versions
  }
  private enum CodingKeys: String, CodingKey { case versions }
  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let versions = try container.decode([PostIdentity].self, forKey: .versions)
    guard let first = versions.first, let valid = Self(versions: versions, containing: first) else {
      throw DecodingError.dataCorruptedError(
        forKey: .versions, in: container, debugDescription: "Invalid edit version identities")
    }
    self = valid
  }
}

public struct PostPatch: Sendable, Equatable, Codable {
  public let id: PostIdentity
  public var author: FieldInput<UserIdentity> = .missing
  public var content: FieldInput<PostContent> = .missing
  public var articlePreview: FieldInput<ArticlePreview> = .missing
  public var communityNote: FieldInput<CommunityNoteReading> = .missing
  public var card: FieldInput<PostCard> = .missing
  public var createdAt: FieldInput<Date> = .missing
  public var source: FieldInput<String> = .missing
  public var counts: [PostCount: FieldInput<Int>] = [:]
  public var media: FieldInput<[Media]> = .missing
  public var quote: FieldInput<PostReference> = .missing
  public var repost: FieldInput<PostReference> = .missing
  public var replyTo: FieldInput<PostIdentity> = .missing
  public var replyAuthor: FieldInput<UserIdentity> = .missing
  public var conversation: FieldInput<PostIdentity> = .missing
  /// Whether X offers to translate the post for this account (`is_translatable`).
  public var translatable: FieldInput<Bool> = .missing
  /// X's translation when the response included one; null when X said none is available.
  public var translation: FieldInput<PostTranslation> = .missing
  /// Optional BCP-47 / ISO language tag reported by X (`legacy.lang`); nil for older archives.
  public var language: FieldInput<String>? = nil
  /// Content declarations; a complete post without `content_disclosure` sends the clear value.
  public var disclosure: FieldInput<ContentDisclosure> = .missing
  /// A media content warning confirmed by the observed visibility interstitial.
  public var mediaWarning: FieldInput<PostMediaWarning> = .missing
  /// Optional for old encoded patches; nil is an absent field, not an unedited claim.
  public var editHistory: FieldInput<PostEditHistory>? = nil
  public var possiblySensitive: FieldInput<Bool>? = nil
  public var sensitiveReadComplete: Bool? = nil
  public init(id: PostIdentity) { self.id = id }
}

/// Read-only work history entry optionally present in user profile payloads.
public struct UserWorkExperience: Sendable, Equatable, Hashable, Codable {
  public let companyName: String
  public let title: String?
  public let companyUsername: String?
  public let startYear: Int?
  public let startMonth: Int?
  public let endYear: Int?
  public let endMonth: Int?

  public init(
    companyName: String,
    title: String? = nil,
    companyUsername: String? = nil,
    startYear: Int? = nil,
    startMonth: Int? = nil,
    endYear: Int? = nil,
    endMonth: Int? = nil
  ) {
    self.companyName = companyName
    self.title = title
    self.companyUsername = companyUsername
    self.startYear = startYear
    self.startMonth = startMonth
    self.endYear = endYear
    self.endMonth = endMonth
  }

  public var dateRangeText: String? {
    func format(year: Int, month: Int?) -> String {
      if let month, (1...12).contains(month) {
        return "\(year)-\(month < 10 ? "0" : "")\(month)"
      }
      return String(year)
    }
    switch (startYear, endYear) {
    case (let start?, let end?):
      return "\(format(year: start, month: startMonth)) – \(format(year: end, month: endMonth))"
    case (let start?, nil):
      return "\(format(year: start, month: startMonth)) –"
    case (nil, let end?):
      return "– \(format(year: end, month: endMonth))"
    case (nil, nil):
      return nil
    }
  }
}

public struct UserPatch: Sendable, Equatable, Codable {
  public let id: UserIdentity
  public let fetchedAt: Date
  public var name: FieldInput<String> = .missing
  public var username: FieldInput<String> = .missing
  public var avatarURL: FieldInput<URL> = .missing
  public var bio: FieldInput<String> = .missing
  public var bannerURL: FieldInput<URL> = .missing
  public var location: FieldInput<String> = .missing
  public var website: FieldInput<URL> = .missing
  public var joinedAt: FieldInput<Date> = .missing
  public var protected: FieldInput<Bool> = .missing
  public var followers: FieldInput<Int> = .missing
  public var following: FieldInput<Int> = .missing
  /// The account's post count as X shows it on the profile, replies and reposts included.
  public var posts: FieldInput<Int> = .missing
  public var visibility: FieldInput<UserVisibility> = .missing
  /// Optional for old encoded patches; nil is an absent field.
  public var verified: FieldInput<Bool>? = nil
  public var workExperience: FieldInput<[UserWorkExperience]>? = nil
  public init(id: UserIdentity, fetchedAt: Date) {
    self.id = id
    self.fetchedAt = fetchedAt
  }
}

public struct PostViewerPatch: Sendable, Equatable, Codable {
  public let account: AccountID
  public let post: PostIdentity
  public var fields: [PostViewerField: FieldInput<Bool>]
  public var visibility: FieldInput<PostVisibility>
  public var conversationMuted: FieldInput<Bool>? = nil
  public init(
    account: AccountID, post: PostIdentity, fields: [PostViewerField: FieldInput<Bool>],
    visibility: FieldInput<PostVisibility> = .missing
  ) {
    self.account = account
    self.post = post
    self.fields = fields
    self.visibility = visibility
  }
}
public struct RelationshipPatch: Sendable, Equatable, Codable {
  public let account: AccountID
  public let user: UserIdentity
  public let fetchedAt: Date
  public var fields: [RelationshipField: FieldInput<Bool>]
  public init(
    account: AccountID, user: UserIdentity, fetchedAt: Date,
    fields: [RelationshipField: FieldInput<Bool>]
  ) {
    self.account = account
    self.user = user
    self.fetchedAt = fetchedAt
    self.fields = fields
  }
}

public struct EntityDelta: Sendable, Equatable, Codable {
  public var posts: [PostPatch] = []
  public var users: [UserPatch] = []
  public var postViewers: [PostViewerPatch] = []
  public var relationships: [RelationshipPatch] = []
  public init() {}
}
