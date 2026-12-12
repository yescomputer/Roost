import RoostDomain
import RoostIdentity

/// Confirmations already use sparse projections on disk. Keep their common interaction fields
/// inline, without two heap dictionaries and a full post body for every dictionary slot.
/// Preserve any other shape exactly so validation still sees unexpected content.
struct CompactPostProjection: Sendable, Equatable, Codable {
  private enum Storage: Sendable, Equatable {
    case compact(CompactFields)
    indirect case full(PostProjection)
  }

  private struct CompactFields: Sendable, Equatable {
    let postID: PostIdentity
    let account: AccountID
    let viewerRevision: UInt64
    let version: PostProjectionVersion?
    var likesCount: Int?
    var repostsCount: Int?
    var bookmarksCount: Int?
    var liked: Bool?
    var reposted: Bool?
    var bookmarked: Bool?

    init(compacting projection: PostProjection) {
      postID = projection.post.id
      account = projection.viewer.account
      viewerRevision = projection.viewer.revision
      version = projection.version
      likesCount = projection.post.counts[.likes]
      repostsCount = projection.post.counts[.reposts]
      bookmarksCount = projection.post.counts[.bookmarks]
      liked = projection.viewer.fields[.liked]
      reposted = projection.viewer.fields[.reposted]
      bookmarked = projection.viewer.fields[.bookmarked]
    }

    /// Check the entire key set, including unrecognised fields. Fall back to PostProjection for
    /// richer records so malformed or disallowed bodies can never be hidden by the fast path.
    private struct Key: CodingKey, ExpressibleByStringLiteral {
      let stringValue: String
      var intValue: Int? { nil }
      init(stringValue: String) { self.stringValue = stringValue }
      init(stringLiteral value: String) { stringValue = value }
      init?(intValue: Int) { nil }
    }

    init?(decoding decoder: any Decoder) throws {
      let root = try decoder.container(keyedBy: Key.self)
      guard root.allKeys.count == (root.contains("version") ? 3 : 2) else { return nil }
      let post = try root.nestedContainer(keyedBy: Key.self, forKey: "post")
      let viewer = try root.nestedContainer(keyedBy: Key.self, forKey: "viewer")
      guard post.allKeys.count == 3, viewer.allKeys.count == 3,
        try post.decode(UInt64.self, forKey: "contentRevision") == 0
      else { return nil }
      postID = try post.decode(PostIdentity.self, forKey: "id")
      account = try viewer.decode(AccountID.self, forKey: "account")
      viewerRevision = try viewer.decode(UInt64.self, forKey: "revision")
      version = try root.decodeIfPresent(PostProjectionVersion.self, forKey: "version")

      // Codable encodes dictionaries with enum keys as alternating key/value pairs.
      var counts = try post.nestedUnkeyedContainer(forKey: "counts")
      while !counts.isAtEnd {
        let key = try counts.decode(PostCount.self)
        let value = try counts.decode(Int.self)
        switch key {
        case .likes: likesCount = value
        case .reposts: repostsCount = value
        case .bookmarks: bookmarksCount = value
        case .replies, .quotes, .views: return nil
        }
      }
      var fields = try viewer.nestedUnkeyedContainer(forKey: "fields")
      while !fields.isAtEnd {
        let key = try fields.decode(PostViewerField.self)
        let value = try fields.decode(Bool.self)
        switch key {
        case .liked: liked = value
        case .reposted: reposted = value
        case .bookmarked: bookmarked = value
        }
      }
    }

    var projection: PostProjection {
      var post = PostRecord(id: postID)
      if let likesCount { post.counts[.likes] = likesCount }
      if let repostsCount { post.counts[.reposts] = repostsCount }
      if let bookmarksCount { post.counts[.bookmarks] = bookmarksCount }
      var viewer = ViewerState(account: account)
      viewer.revision = viewerRevision
      if let liked { viewer.fields[.liked] = liked }
      if let reposted { viewer.fields[.reposted] = reposted }
      if let bookmarked { viewer.fields[.bookmarked] = bookmarked }
      return PostProjection(post: post, viewer: viewer, version: version)
    }
  }

  private let storage: Storage

  init(compacting projection: PostProjection) {
    storage = .compact(CompactFields(compacting: projection))
  }

  init(_ projection: PostProjection) {
    let candidate = CompactFields(compacting: projection)
    if candidate.projection == projection {
      storage = .compact(candidate)
    } else {
      storage = .full(projection)
    }
  }

  init(from decoder: any Decoder) throws {
    if let fields = try CompactFields(decoding: decoder) {
      storage = .compact(fields)
    } else {
      self = Self(try PostProjection(from: decoder))
    }
  }

  func encode(to encoder: any Encoder) throws {
    try projection.encode(to: encoder)
  }

  var isCompact: Bool {
    if case .compact = storage { return true }
    return false
  }

  var postID: PostIdentity {
    switch storage {
    case .compact(let fields): fields.postID
    case .full(let value): value.post.id
    }
  }

  var version: PostProjectionVersion? {
    switch storage {
    case .compact(let fields): fields.version
    case .full(let value): value.version
    }
  }

  var projection: PostProjection {
    switch storage {
    case .compact(let fields): fields.projection
    case .full(let value): value
    }
  }

  func isValid(for key: PostIdentity, account: AccountID) -> Bool {
    switch storage {
    case .compact(let fields):
      return key == fields.postID
        && fields.postID.provider == account.provider
        && !fields.postID.postID.isEmpty
        && fields.account == account
    case .full(let value):
      return key == value.post.id
        && value.post.id.provider == account.provider
        && !value.post.id.postID.isEmpty
        && value.viewer.account == account
        && value.post.content == nil
        && value.post.media == nil
        && value.post.card == nil
    }
  }
}
