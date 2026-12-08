#if DEBUG
  import RoostLive
  import RoostPlatform
  public import Foundation
  public import RoostDomain
  public import RoostIdentity
  import RoostProtocol

  /// Debug-only local remote substitute. Its durable ledger permits ordinary cold-reopen
  /// verification without contacting X or making another synthetic create.
  public actor SyntheticThreadPosts: ThreadPostVerifying {
    private struct Post: Sendable, Codable {
      let id: String
      let owner: AccountID
      let text: String
      let mediaIDs: [String]
      let mediaEvidence: [PostMediaEvidence]?
      let communityID: String?
      var quotedID: String? = nil
      var card: JSONValue? = nil
      let parent: String?
      let conversation: String
      /// Stamped when the create is confirmed, so the detail shows a time like a real post.
      var createdAt: Date? = nil
    }
    private let file: URL
    private var posts: [String: Post]
    public init(root: URL) throws {
      file = root.appendingPathComponent("synthetic-thread-posts-v1.json")
      if FileManager.default.fileExists(atPath: file.path) {
        posts = try JSONDecoder().decode([String: Post].self, from: Data(contentsOf: file))
      } else {
        posts = [:]
      }
    }
    public func createThreadItem(
      text: String, target: DraftTarget, mediaIDs: [String], owner: AccountRef,
      options: DraftPostOptions = .default, onDispatched: (@Sendable () -> Void)? = nil
    ) throws -> PostIdentity {
      guard options.isDefault, mediaIDs.allSatisfy({ $0.hasPrefix("synthetic-media-") }) else {
        throw PublishingError.unavailable
      }
      let id = "synthetic-thread-" + UUID().uuidString
      let parent: Post?
      switch target {
      case .newPost: parent = nil
      case .reply(let post):
        guard let existing = posts[post.postID], existing.owner == owner.id else {
          throw PublishingError.unavailable
        }
        parent = existing
      default: throw PublishingError.unavailable
      }
      onDispatched?()
      let value = Post(
        id: id, owner: owner.id, text: text, mediaIDs: mediaIDs,
        mediaEvidence: nil, communityID: nil,
        parent: parent?.id, conversation: parent?.conversation ?? id)
      return try save(value)
    }

    public func createPost(text: String, target: DraftTarget, mediaIDs: [String], owner: AccountRef)
      throws -> PostIdentity
    {
      if target == .newPost {
        return try createThreadItem(
          text: text, target: target, mediaIDs: mediaIDs, owner: owner,
          options: DraftPostOptions(), onDispatched: nil)
      }
      guard mediaIDs.allSatisfy({ $0.hasPrefix("synthetic-media-") }) else {
        throw PublishingError.unavailable
      }
      let referenced: PostIdentity
      switch target {
      case .reply(let post), .quote(let post): referenced = post
      default: throw PublishingError.unavailable
      }
      let stored = posts[referenced.postID]
      let fixture = SyntheticTimelines.postResult(referenced.postID)
      guard stored?.owner == owner.id || fixture != nil else { throw PublishingError.unavailable }
      let replying = target == .reply(referenced)
      let id = "synthetic-post-" + UUID().uuidString
      return try save(
        Post(
          id: id, owner: owner.id, text: text, mediaIDs: mediaIDs, mediaEvidence: nil,
          communityID: nil, quotedID: replying ? nil : referenced.postID,
          parent: replying ? referenced.postID : nil,
          conversation: replying
            ? stored?.conversation ?? fixture?.at(["legacy", "conversation_id_str"])?.stringValue
              ?? referenced.postID : id))
    }

    public func createPoll(text: String, card: CreatedPollCard, owner: AccountRef) throws
      -> PostIdentity
    {
      let id = "synthetic-poll-" + UUID().uuidString
      return try save(
        Post(
          id: id, owner: owner.id, text: text, mediaIDs: [], mediaEvidence: nil, communityID: nil,
          card: SyntheticTimelines.createdPollPost(id, text: text, card: card, owner: owner).at([
            "card"
          ]),
          parent: nil, conversation: id))
    }

    public func createPhotoVideo(text: String, media: [PostMediaEvidence], owner: AccountRef) throws
      -> PostIdentity
    {
      guard MixedMediaIntent.supported(media),
        media.allSatisfy({ $0.id.hasPrefix("synthetic-media-") })
      else { throw PublishingError.unavailable }
      let id = "synthetic-mixed-" + UUID().uuidString
      return try save(
        Post(
          id: id, owner: owner.id, text: text, mediaIDs: media.map(\.id), mediaEvidence: media,
          communityID: nil,
          parent: nil, conversation: id))
    }

    public func createPhotoVideo(
      text: String, target: DraftTarget, media: [PostMediaEvidence], owner: AccountRef
    ) throws -> PostIdentity {
      guard MixedMediaIntent.supported(media),
        media.allSatisfy({ $0.id.hasPrefix("synthetic-media-") })
      else { throw PublishingError.unavailable }
      let parent: Post?
      let quote: String?
      switch target {
      case .newPost:
        parent = nil
        quote = nil
      case .reply(let post), .quote(let post):
        guard let existing = posts[post.postID], existing.owner == owner.id,
          existing.communityID == nil
        else { throw PublishingError.unavailable }
        parent = target == .reply(post) ? existing : nil
        quote = target == .quote(post) ? existing.id : nil
      case .community: throw PublishingError.unavailable
      }
      let id = "synthetic-mixed-" + UUID().uuidString
      return try save(
        Post(
          id: id, owner: owner.id, text: text, mediaIDs: media.map(\.id), mediaEvidence: media,
          communityID: nil, quotedID: quote, parent: parent?.id,
          conversation: parent?.conversation ?? id))
    }

    public func createCommunity(
      text: String, target: CommunityDraftTarget, owner: AccountRef,
      media: [PostMediaEvidence] = []
    )
      throws -> PostIdentity
    {
      guard target.isValid, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
        media.isEmpty
          || (MixedMediaIntent.supported(media)
            && media.allSatisfy({ $0.id.hasPrefix("synthetic-media-") }))
      else {
        throw PublishingError.unavailable
      }
      let id = "synthetic-community-" + UUID().uuidString
      return try save(
        Post(
          id: id, owner: owner.id, text: text, mediaIDs: media.map(\.id),
          mediaEvidence: media.isEmpty ? nil : media,
          communityID: target.id, parent: nil, conversation: id))
    }

    private func save(_ value: Post) throws -> PostIdentity {
      var value = value
      if value.createdAt == nil { value.createdAt = Date() }
      var next = posts
      next[value.id] = value
      try FileManager.default.createDirectory(
        at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
      try JSONEncoder().encode(next).write(to: file, options: .atomic)
      posts = next
      return PostIdentity(postID: value.id)
    }
    public func detail(_ post: PostIdentity, owner: AccountRef) throws -> ThreadPostDetail {
      guard let value = posts[post.postID], value.owner == owner.id else {
        throw ThreadDetailError.unconfirmed
      }
      return try ThreadPostDetail.decode(
        detailResponse(value), timelinePath: ["threaded_conversation_with_injections_v2"],
        post: post)
    }
    private func detailResponse(_ value: Post) -> JSONValue {
      let owner = value.owner
      var legacy: [String: JSONValue] = [
        "id_str": .string(value.id), "user_id_str": .string(owner.userID),
        "conversation_id_str": .string(value.conversation), "full_text": .string(value.text),
        "is_quote_status": .bool(value.quotedID != nil),
        "entities": .object(["urls": .array([]), "media": .array([])]),
        "extended_entities": .object([
          "media": .array(
            value.mediaIDs.map { id in
              var fields: [String: JSONValue] = ["id_str": .string(id)]
              if let evidence = value.mediaEvidence?.first(where: { $0.id == id }) {
                fields["type"] = .string(evidence.kind.rawValue)
                if let alt = evidence.altText { fields["ext_alt_text"] = .string(alt) }
              }
              return .object(fields)
            })
        ]),
      ]
      if let quote = value.quotedID { legacy["quoted_status_id_str"] = .string(quote) }
      if let createdAt = value.createdAt { legacy["created_at"] = .string(Self.xDate(createdAt)) }
      if let parent = value.parent {
        legacy["in_reply_to_status_id_str"] = .string(parent)
        let author =
          posts[parent]?.owner.userID
          ?? SyntheticTimelines.postResult(parent)?.at([
            "core", "user_results", "result", "rest_id",
          ])?.stringValue
        if let author { legacy["in_reply_to_user_id_str"] = .string(author) }
      }
      var fields: [String: JSONValue] = [
        "__typename": .string("Tweet"), "rest_id": .string(value.id),
        "is_translatable": .bool(false), "legacy": .object(legacy),
        "core": .object([
          "user_results": SyntheticTimelines.user(
            SyntheticTimelines.postingUser(owner.userID))
        ]),
      ]
      if let card = value.card { fields["card"] = card }
      if let community = value.communityID {
        fields["community_results"] = .object([
          "result": .object(["__typename": .string("Community"), "id_str": .string(community)])
        ])
      }
      let tweet = JSONValue.object(fields)
      return .object([
        "threaded_conversation_with_injections_v2":
          .object([
            "instructions": .array([
              .object([
                "type": .string("TimelineAddEntries"),
                "entries": .array([
                  .object([
                    "content": .object([
                      "itemContent": .object(["tweet_results": .object(["result": tweet])])
                    ])
                  ])
                ]),
              ])
            ])
          ])
      ])
    }
    /// The same durable local ledger serves ordinary reading after a confirmed create.
    /// X's `legacy.created_at` text form.
    private static func xDate(_ date: Date) -> String {
      let formatter = DateFormatter()
      formatter.locale = Locale(identifier: "en_US_POSIX")
      formatter.timeZone = TimeZone(identifier: "UTC")
      formatter.dateFormat = "EEE MMM dd HH:mm:ss Z yyyy"
      return formatter.string(from: date)
    }
    func postPage(query: QueryIdentity) -> SyntheticTimelines.Page? {
      guard query.timeline == .post, let id = query.owner,
        let value = posts[id], value.owner == query.account,
        let result = detailResponse(value).at([
          "threaded_conversation_with_injections_v2", "instructions",
        ])?.arrayValue?.first?.at(["entries"])?.arrayValue?.first?.at([
          "content", "itemContent", "tweet_results",
        ])
      else { return nil }
      return SyntheticTimelines.Page(
        shape: .singlePost,
        payload: .object(["synthetic": .object(["timeline": result])]))
    }

    func communityEntries(account: AccountID, community: String) -> [JSONValue] {
      posts.values.filter { $0.owner == account && $0.communityID == community }.sorted {
        $0.id < $1.id
      }.enumerated().compactMap { index, value in
        guard
          let content = detailResponse(value).at([
            "threaded_conversation_with_injections_v2", "instructions",
          ])?.arrayValue?.first?.at(["entries"])?.arrayValue?.first?.at(["content"])
        else { return nil }
        return .object([
          "entryId": .string("tweet-" + value.id), "sortIndex": .string(String(1000 + index)),
          "content": .object([
            "entryType": .string("TimelineTimelineItem"),
            "itemContent": .object([
              "itemType": .string("TimelineTweet"),
              "tweet_results": content.at(["itemContent", "tweet_results"]) ?? .null,
            ]),
          ]),
        ])
      }
    }
  }
#endif
