public import Foundation
import RoostContracts
public import RoostDomain
public import RoostIdentity
import RoostMedia
import RoostNetworking
import RoostPlatform
import RoostProtocol
import RoostText

/// New posts, replies, quotes and deleting the account's own posts on X, through the account's
/// request context like every write. A post counts as created only when X returns its ID, and
/// as deleted only when X answers with `delete_tweet`. Photos are attached by the media IDs
/// their upload (X-MEDIA-01) returned.
public struct LivePostPublisher: PostCreating, PostDeleting {
  /// The address of a post to quote, under its author's username when it is known.
  public typealias QuoteAddress = @Sendable (PostIdentity, AccountRef) async -> URL?
  private let sender: LiveRequestSender
  let context: LiveRequestContext
  private let catalog: ReviewedPublishingCatalog?
  private let challenges: ChallengeCoordinator
  private let quoteAddress: QuoteAddress
  let mixedVerifier: LiveThreadPostVerifier
  private let communityPublisher: LiveCommunityPublisher
  private let onCreated: (@Sendable (PostIdentity, EntityDelta, AccountRef) async -> Void)?

  public init(
    context: LiveRequestContext,
    catalog: ReviewedPublishingCatalog?,
    quoteAddress: @escaping QuoteAddress = { post, _ in CanonicalLink.post(post, username: nil) },
    onCreated: (@Sendable (PostIdentity, EntityDelta, AccountRef) async -> Void)? = nil
  ) {
    sender = context.sender
    self.context = context
    self.catalog = catalog
    self.challenges = context.challenges
    self.quoteAddress = quoteAddress
    self.onCreated = onCreated
    mixedVerifier = LiveThreadPostVerifier(context: context, kind: "mixed-media-detail")
    communityPublisher = LiveCommunityPublisher(sender: sender, configured: catalog != nil)
  }

  public var communityPublishingAvailable: Bool { communityPublisher.communityPublishingAvailable }
  public var communityMediaPublishingAvailable: Bool {
    communityPublisher.communityMediaPublishingAvailable
  }

  public func validatePhotoVideoCommunityPublishing(
    target: CommunityDraftTarget, mediaCount: Int, owner: AccountRef
  ) async throws {
    try await communityPublisher.validatePhotoVideoCommunityPublishing(
      target: target, mediaCount: mediaCount, owner: owner)
  }

  public func createPhotoVideoCommunityPost(
    text: String, target: CommunityDraftTarget, media: [PostMediaEvidence], owner: AccountRef,
    beforeSend: @escaping @Sendable () async throws -> Void,
    onDispatched: (@Sendable () -> Void)? = nil
  ) async throws -> PostIdentity {
    try await communityPublisher.createPhotoVideoCommunityPost(
      text: text, target: target, media: media, owner: owner, beforeSend: beforeSend,
      onDispatched: onDispatched)
  }

  public func readCommunity(_ id: String, owner: AccountRef) async throws -> CommunityPostingContext
  {
    try await communityPublisher.readCommunity(id, owner: owner)
  }

  public func createCommunityPost(
    text: String, target: CommunityDraftTarget, owner: AccountRef,
    beforeSend: @escaping @Sendable () async throws -> Void,
    onDispatched: (@Sendable () -> Void)? = nil
  ) async throws -> PostIdentity {
    try await communityPublisher.createCommunityPost(
      text: text, target: target, owner: owner, beforeSend: beforeSend,
      onDispatched: onDispatched)
  }

  public func validatePhotoVideoPublishing(owner: AccountRef) async throws {
    try await validatePhotoVideoPublishing(mediaCount: 2, owner: owner)
  }

  public func validatePhotoVideoPublishing(mediaCount: Int, owner: AccountRef) async throws {
    try Task.checkCancellation()
    _ = try await configured(owner) { $0.createPhotoVideo(browser: $1, mediaCount: mediaCount) }
  }

  public func validatePhotoVideoPublishing(
    target: DraftTarget, mediaCount: Int, owner: AccountRef
  ) async throws {
    try Task.checkCancellation()
    _ = try await configured(owner) {
      $0.createPhotoVideo(browser: $1, target: target, mediaCount: mediaCount)
    }
    _ = try await mixedMediaParent(target, owner: owner)
  }

  private func mixedMediaParent(_ target: DraftTarget, owner: AccountRef) async throws
    -> ThreadPostDetail?
  {
    switch target {
    case .newPost: return nil
    case .reply(let post), .quote(let post):
      let detail = try await mixedVerifier.detail(post, owner: owner)
      guard
        MixedMediaIntent.acceptsParent(
          detail, target: target,
          author: UserIdentity(userID: owner.id.userID))
      else { throw PublishingError.unavailable }
      return detail
    case .community: throw PublishingError.unavailable
    }
  }

  public func createPhotoVideo(text: String, media: [PostMediaEvidence], owner: AccountRef)
    async throws -> PostIdentity
  {
    try await createPhotoVideo(
      text: text, target: .newPost, media: media, owner: owner, beforeSend: {})
  }

  public func createPhotoVideo(
    text: String, target: DraftTarget, media: [PostMediaEvidence], owner: AccountRef,
    beforeSend: @escaping @Sendable () async throws -> Void
  ) async throws -> PostIdentity {
    try await createPhotoVideo(
      text: text, target: target, media: media, owner: owner, beforeSend: beforeSend,
      onDispatched: nil)
  }

  public func createPhotoVideo(
    text: String, target: DraftTarget, media: [PostMediaEvidence], owner: AccountRef,
    beforeSend: @escaping @Sendable () async throws -> Void,
    onDispatched: (@Sendable () -> Void)?
  ) async throws -> PostIdentity {
    guard MixedMediaIntent.supported(media), PostLength.remaining(text) >= 0 else {
      throw PublishingError.unavailable
    }
    // The parent was read once by the preflight, before any upload.
    let (profile, browser) = try await configured(owner) {
      $0.createPhotoVideo(browser: $1, target: target, mediaCount: media.count)
    }
    var values: [String: JSONValue] = [
      "tweet_text": .string(text),
      "media": .object([
        "media_entities": .array(
          media.map { .object(["media_id": .string($0.id), "tagged_users": .array([])]) }),
        "possibly_sensitive": .bool(false),
      ]),
    ]
    switch target {
    case .newPost: break
    case .reply(let post):
      values["reply"] = .object([
        "in_reply_to_tweet_id": .string(post.postID), "exclude_reply_user_ids": .array([]),
      ])
    case .quote(let post):
      guard let address = await quoteAddress(post, owner),
        address.scheme == "https", LinkResolver.resolve(address) == .route(.post(post))
      else {
        throw PublishingError.unavailable
      }
      values["attachment_url"] = .string(address.absoluteString)
    case .community: throw PublishingError.unavailable
    }
    // Validate the exact request before granting a durable attempt. An unavailable parent or
    // request must leave an editable draft, while a sent write must never replay.
    _ = try profile.payload(values)
    try Task.checkCancellation()
    try await beforeSend()
    return try await send(
      profile, kind: "mixed-media-create", values: values, owner: owner, browser: browser,
      scope: .background, onDispatched: onDispatched
    ) { data in
      try Self.confirmPhotoVideoAcknowledgement(data)
    }
  }

  static func optionValues(_ options: DraftPostOptions) -> [String: JSONValue] {
    var values: [String: JSONValue] = [:]
    if let control = options.creationControl {
      values["conversation_control"] = control
    }
    if !options.disclosure.isEmpty {
      var disclosure: [String: JSONValue] = [:]
      if options.disclosure.aiGeneratedMedia {
        disclosure["ai_generated_disclosure"] = .object([
          "has_ai_generated_media": .bool(true),
          "ai_generated_detection_source": .string("UserDeclared"),
        ])
      }
      if options.disclosure.paidPromotion {
        disclosure["advertising_disclosure"] = .object(["is_paid_promotion": .bool(true)])
      }
      values["content_disclosure"] = .object(disclosure)
    }
    return values
  }

  static func confirmPhotoVideoAcknowledgement(_ data: JSONValue) throws -> PostIdentity {
    guard let result = data.at(["create_tweet", "tweet_results", "result"]),
      let id = (result.at(["tweet"]) ?? result).at(["rest_id"])?.stringValue, !id.isEmpty
    else { throw PublishingError.rejected }
    return PostIdentity(postID: id)
  }

  public func create(text: String, target: DraftTarget, mediaIDs: [String], owner: AccountRef)
    async throws -> PostIdentity
  {
    try await create(
      text: text, target: target, mediaIDs: mediaIDs, owner: owner, options: .default)
  }

  public func create(
    text: String, target: DraftTarget, mediaIDs: [String], owner: AccountRef,
    options: DraftPostOptions
  ) async throws -> PostIdentity {
    try await create(
      text: text, target: target, mediaIDs: mediaIDs, owner: owner, options: options,
      onDispatched: nil)
  }

  public func create(
    text: String, target: DraftTarget, mediaIDs: [String], owner: AccountRef,
    options: DraftPostOptions, onDispatched: (@Sendable () -> Void)?
  ) async throws -> PostIdentity {
    guard mediaIDs.count <= 4, !mediaIDs.contains(where: \.isEmpty) else {
      throw PublishingError.unavailable
    }
    if case .reply = target, options.reply != .everyone {
      // X refused a reply audience on a reply (service code 430).
      throw PublishingError.unavailable
    }
    // The two observed forms: no media, or uploaded photos without tags or a sensitive flag.
    var values: [String: JSONValue] = [
      "tweet_text": .string(text),
      "media": .object([
        "media_entities": .array(
          mediaIDs.map {
            .object(["media_id": .string($0), "tagged_users": .array([])])
          }),
        "possibly_sensitive": .bool(false),
      ]),
    ]
    values.merge(Self.optionValues(options)) { _, new in new }
    switch target {
    case .newPost: break
    case .reply(let post):
      values["reply"] = .object([
        "in_reply_to_tweet_id": .string(post.postID), "exclude_reply_user_ids": .array([]),
      ])
    case .quote(let post):
      guard let address = await quoteAddress(post, owner) else {
        throw PublishingError.unavailable
      }
      values["attachment_url"] = .string(address.absoluteString)
    case .community: throw PublishingError.unavailable
    }
    let (profile, browser) = try await configured(owner) {
      $0.create(browser: $1, version: 12)
    }
    // Non-idempotent CreateTweet sends exactly once; challenge recovery must never replay
    // a creation after it has been dispatched to the transport.
    return try await send(
      profile, kind: "create", values: values, owner: owner, browser: browser, scope: .background,
      onDispatched: onDispatched
    ) { data in
      guard
        let id = data.at(["create_tweet", "tweet_results", "result", "rest_id"])?.stringValue
          ?? data.at(["create_tweet", "tweet_results", "result", "tweet", "rest_id"])?
          .stringValue,
        !id.isEmpty
      else { throw PublishingError.rejected }
      return PostIdentity(postID: id)
    }
  }

  public func validatePollPublishing(owner: AccountRef) async throws {
    try Task.checkCancellation()
    _ = try await configured(owner) { $0.createPoll(browser: $1) }
  }

  /// The ordinary reviewed new-post/reply payload, with a single transport attempt and no
  /// challenge replay. Its acknowledgement is retained until fresh thread topology is read.
  public func createThreadItem(
    text: String, target: DraftTarget, mediaIDs: [String], owner: AccountRef
  ) async throws -> PostIdentity {
    try await createThreadItem(
      text: text, target: target, mediaIDs: mediaIDs, owner: owner, options: .default)
  }

  public func createThreadItem(
    text: String, target: DraftTarget, mediaIDs: [String], owner: AccountRef,
    options: DraftPostOptions
  ) async throws -> PostIdentity {
    try await createThreadItem(
      text: text, target: target, mediaIDs: mediaIDs, owner: owner, options: options,
      onDispatched: nil)
  }

  public func createThreadItem(
    text: String, target: DraftTarget, mediaIDs: [String], owner: AccountRef,
    options: DraftPostOptions, onDispatched: (@Sendable () -> Void)?
  ) async throws -> PostIdentity {
    // A later thread item did not observe a reply audience or declaration; only the first
    // item's caller supplies choices, and the coordinator refuses them on children.
    guard mediaIDs.count <= 4, !mediaIDs.contains(where: \.isEmpty),
      PostLength.remaining(text) >= 0,
      !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !mediaIDs.isEmpty
    else { throw PublishingError.unavailable }
    var values: [String: JSONValue] = [
      "tweet_text": .string(text),
      "media": .object([
        "media_entities": .array(
          mediaIDs.map {
            .object(["media_id": .string($0), "tagged_users": .array([])])
          }), "possibly_sensitive": .bool(false),
      ]),
    ]
    values.merge(Self.optionValues(options)) { _, new in new }
    switch target {
    case .newPost: break
    case .reply(let parent):
      guard !parent.postID.isEmpty else { throw PublishingError.unavailable }
      values["reply"] = .object([
        "in_reply_to_tweet_id": .string(parent.postID), "exclude_reply_user_ids": .array([]),
      ])
    case .quote, .community: throw PublishingError.unavailable
    }
    let (profile, browser) = try await configured(owner) {
      $0.create(browser: $1, version: 12)
    }
    return try await send(
      profile, kind: "thread-create", values: values, owner: owner, browser: browser,
      scope: .background, onDispatched: onDispatched
    ) { data in
      guard let result = data.at(["create_tweet", "tweet_results", "result"]),
        let id = (result.at(["tweet"]) ?? result).at(["rest_id"])?.stringValue,
        !id.isEmpty
      else { throw PublishingError.rejected }
      return PostIdentity(postID: id)
    }
  }

  public func validatePhotoVideoThreadPublishing(
    target: DraftTarget, parent: ThreadMediaParent?, mediaCount: Int, owner: AccountRef
  ) async throws {
    _ = try await configured(owner) {
      $0.createPhotoVideoThread(browser: $1, target: target, mediaCount: mediaCount)
    }
    try await validateThreadMediaParent(target, parent: parent, owner: owner)
  }

  private func validateThreadMediaParent(
    _ target: DraftTarget, parent: ThreadMediaParent?, owner: AccountRef
  ) async throws {
    switch target {
    case .newPost:
      guard parent == nil else { throw PublishingError.unavailable }
    case .reply(let post):
      guard let parent, parent.confirmation.post == post else { throw PublishingError.unavailable }
      let detail = try await mixedVerifier.detail(post, owner: owner)
      guard parent.matches(detail, owner: owner) else { throw PublishingError.unavailable }
    case .quote, .community: throw PublishingError.unavailable
    }
  }

  public func createPhotoVideoThreadItem(
    text: String, target: DraftTarget, parent: ThreadMediaParent?, media: [PostMediaEvidence],
    owner: AccountRef, beforeSend: @escaping @Sendable () async throws -> Void,
    onDispatched: (@Sendable () -> Void)? = nil
  ) async throws -> PostIdentity {
    guard MixedMediaIntent.supported(media), PostLength.remaining(text) >= 0 else {
      throw PublishingError.unavailable
    }
    let (profile, browser) = try await configured(owner) {
      $0.createPhotoVideoThread(browser: $1, target: target, mediaCount: media.count)
    }
    // The preflight read the parent once; here only its identity must still line up.
    switch target {
    case .newPost:
      guard parent == nil else { throw PublishingError.unavailable }
    case .reply(let post):
      guard parent?.confirmation.post == post else { throw PublishingError.unavailable }
    case .quote, .community: throw PublishingError.unavailable
    }
    var values: [String: JSONValue] = [
      "tweet_text": .string(text),
      "media": .object([
        "media_entities": .array(
          media.map {
            .object(["media_id": .string($0.id), "tagged_users": .array([])])
          }), "possibly_sensitive": .bool(false),
      ]),
    ]
    if case .reply(let post) = target {
      values["reply"] = .object([
        "in_reply_to_tweet_id": .string(post.postID), "exclude_reply_user_ids": .array([]),
      ])
    }
    let payload = try profile.payload(values)
    return try await sender.send(
      profile.endpoint, bearer: profile.bearer, transactionIDs: profile.transactionIDs,
      owner: owner, browser: browser, scope: .background, challengePolicy: .stopWithoutReplay,
      beforeSend: beforeSend,
      wasDispatched: onDispatched,
      record: { record(profile.endpoint, kind: "thread-mixed-create", failure: $0, status: $1) },
      build: { try .graphQL(profile.endpoint, payload: payload, headers: profile.requestHeaders) },
      decode: { envelope in
        guard envelope.error.serviceErrors.isEmpty, let data = envelope.data else {
          throw PublishingError.rejected
        }
        return try Self.confirmPhotoVideoAcknowledgement(data)
      })
  }

  /// Only a new text poll. A post ID alone cannot confirm that the requested card is attached.
  public func createPoll(text: String, card: CreatedPollCard, owner: AccountRef) async throws
    -> PostIdentity
  {
    try await createPoll(text: text, card: card, owner: owner, onDispatched: nil)
  }

  public func createPoll(
    text: String, card: CreatedPollCard, owner: AccountRef,
    onDispatched: (@Sendable () -> Void)?
  ) async throws -> PostIdentity {
    try Task.checkCancellation()
    guard card.owner == owner else { throw OwnershipError.superseded }
    guard card.input.choiceImageMediaIDs == nil else { throw PublishingError.unavailable }
    guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      PostLength.remaining(text) >= 0
    else { throw PublishingError.unavailable }
    let (profile, browser) = try await configured(owner) { $0.createPoll(browser: $1) }
    // Like card creation, this new flow stops at a challenge instead of replaying a write.
    return try await send(
      profile, kind: "poll",
      values: [
        "tweet_text": .string(text), "card_uri": .string(card.cardURI),
      ], owner: owner, browser: browser, scope: .background, onDispatched: onDispatched
    ) { data in
      guard let result = data.at(["create_tweet", "tweet_results", "result"]) else {
        throw PublishingError.rejected
      }
      let post = result.at(["tweet"]) ?? result
      guard let id = post.at(["rest_id"])?.stringValue, !id.isEmpty,
        post.at(["card", "legacy", "url"])?.stringValue == card.cardURI
      else {
        throw PublishingError.rejected
      }
      return PostIdentity(postID: id)
    }
  }

  public func delete(_ post: PostIdentity, owner: AccountRef) async throws {
    let (profile, browser) = try await configured(owner) { $0.delete(browser: $1) }
    try await send(
      profile, kind: "delete", values: ["tweet_id": .string(post.postID)], owner: owner,
      browser: browser, scope: .page
    ) { data in
      guard case .object? = data.at(["delete_tweet"]) else { throw PublishingError.rejected }
    }
  }

  public func validateChoiceImagePollPublishing(owner: AccountRef) async throws {
    try Task.checkCancellation()
    _ = try await configured(owner) { $0.createChoiceImagePoll(browser: $1) }
  }

  /// One attempt with an existing card; no card creation or challenge write replay occurs here.
  public func createChoiceImagePoll(
    text: String, card: CreatedPollCard, owner: AccountRef,
    onDispatched: (@Sendable () -> Void)? = nil
  ) async throws -> PostIdentity {
    try Task.checkCancellation()
    guard card.owner == owner else { throw OwnershipError.superseded }
    guard card.input.choiceImageMediaIDs != nil, card.input.isSupported,
      Self.validChoiceImageCardURI(card.cardURI),
      !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      PostLength.remaining(text) >= 0
    else { throw PublishingError.unavailable }
    let (profile, browser) = try await configured(owner) { $0.createChoiceImagePoll(browser: $1) }
    return try await send(
      profile, kind: "choice-image-poll",
      values: ["tweet_text": .string(text), "card_uri": .string(card.cardURI)],
      owner: owner, browser: browser, scope: .background, onDispatched: onDispatched
    ) { data in
      try Self.confirmChoiceImagePoll(data, cardURI: card.cardURI)
    }
  }

  public static func validChoiceImageCardURI(_ uri: String) -> Bool {
    uri.hasPrefix("card://") && uri.utf8.count > 7 && uri.utf8.count <= 4096
      && !uri.unicodeScalars.contains {
        CharacterSet.whitespacesAndNewlines.union(.controlCharacters).contains($0)
      }
  }

  static func confirmChoiceImagePoll(_ data: JSONValue, cardURI: String) throws -> PostIdentity {
    guard let result = data.at(["create_tweet", "tweet_results", "result"]) else {
      throw PublishingError.rejected
    }
    let post = result.at(["tweet"]) ?? result
    guard let id = post.at(["rest_id"])?.stringValue, !id.isEmpty,
      post.at(["card", "legacy", "url"])?.stringValue == cardURI
    else { throw PublishingError.rejected }
    return PostIdentity(postID: id)
  }

  func configured(
    _ owner: AccountRef,
    _ pick: (ReviewedPublishingCatalog, BrowserProfile) -> PublishingRequestProfile?
  ) async throws -> (PublishingRequestProfile, BrowserProfile) {
    guard let catalog, let browser = await sender.service.browserProfile(for: owner),
      let profile = pick(catalog, browser),
      sender.permits(
        profile.endpoint, bearer: profile.bearer, transactionIDs: profile.transactionIDs)
    else { throw PublishingError.unavailable }
    return (profile, browser)
  }

  func send<Value: Sendable>(
    _ profile: PublishingRequestProfile, kind: String, values: [String: JSONValue],
    owner: AccountRef, browser: BrowserProfile, scope: RequestScope,
    onDispatched: (@Sendable () -> Void)? = nil,
    confirm: @escaping @Sendable (JSONValue) throws -> Value
  ) async throws -> Value {
    let endpoint = profile.endpoint
    let payload = try profile.payload(values)
    let headers = profile.requestHeaders
    // Background creation survives page teardown, never a session replacement before send.
    let (value, seed) = try await sender.send(
      endpoint, bearer: profile.bearer, transactionIDs: profile.transactionIDs, owner: owner,
      browser: browser, scope: scope,
      challengePolicy: .stopWithoutReplay, wasDispatched: onDispatched,
      record: { record(endpoint, kind: kind, failure: $0, status: $1) },
      build: { try .graphQL(endpoint, payload: payload, headers: headers) },
      decode: { envelope in
        guard let data = envelope.data else { throw PublishingError.rejected }
        let value = try confirm(data)
        let seed = (value as? PostIdentity).flatMap {
          try? TimelineNormalizer.createdPost(data, post: $0, owner: owner)
        }
        return (value, seed)
      })
    if let post = value as? PostIdentity, let seed { await onCreated?(post, seed, owner) }
    return value
  }

  private func record(
    _ endpoint: PipelineEndpoint, kind: String, failure: (any Error)?, status: Int?
  ) {
    sender.recordPublishing(
      contractID: endpoint.key.contractID, kind: kind, failure: failure, status: status)
  }
}
