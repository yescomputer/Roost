#if DEBUG
  import RoostLive
  public import Foundation
  import RoostContracts
  public import RoostDomain
  public import RoostIdentity
  public import RoostMedia
  import RoostNetworking
  import RoostProtocol
  import RoostText
  import RoostPlatform
  /// Local UI-test uploads, without contacting X: each step is confirmed after a short pause.
  public nonisolated struct SyntheticUploadCommands: MediaUploadCommands {
    public init() {}
    public func initialize(
      totalBytes: Int, mediaType: String, category: String, owner: AccountRef
    ) async throws -> String {
      try await Task.sleep(for: .milliseconds(200))
      return "synthetic-media-" + String(UInt32.random(in: 10_000...99_999))
    }
    public func append(
      mediaID: String, segmentIndex: Int, segment: URL, owner: AccountRef,
      progress: (@Sendable (Int) -> Void)? = nil
    )
      async throws
    { try await Task.sleep(for: .milliseconds(200)) }
    public func finalize(mediaID: String, originalMD5: String, owner: AccountRef) async throws
      -> ProcessingState
    {
      try await Task.sleep(for: .milliseconds(200))
      return .succeeded
    }
    public func status(mediaID: String, owner: AccountRef) async throws -> ProcessingState {
      .succeeded
    }
  }

  /// Local UI-test publishing, without contacting X: posts and deletions are confirmed after a
  /// short pause, and each new post gets its own synthetic ID.
  public nonisolated struct SyntheticPostPublisher: PostCreating, PostDeleting {
    private let writes: SyntheticWrites
    private let threads: SyntheticThreadPosts?
    public enum CreateMode: Sendable {
      case success, loseAcknowledgement, postingLimit, partialPostingLimit
    }
    private let createMode: CreateMode
    private let onCreated: (@Sendable (PostIdentity, AccountRef) async -> Void)?
    /// Deleted posts are kept in `writes`, which the synthetic pages read back as deleted.
    public init(
      writes: SyntheticWrites, threads: SyntheticThreadPosts? = nil,
      createMode: CreateMode = .success,
      onCreated: (@Sendable (PostIdentity, AccountRef) async -> Void)? = nil
    ) {
      self.writes = writes
      self.threads = threads
      self.createMode = createMode
      self.onCreated = onCreated
    }
    public var communityPublishingAvailable: Bool { threads != nil }
    public var communityMediaPublishingAvailable: Bool { threads != nil }
    public func readCommunity(_ id: String, owner: AccountRef) async throws
      -> CommunityPostingContext
    {
      guard
        let raw = (SyntheticTimelines.communities + [SyntheticTimelines.approvalCommunity]).first(
          where: { $0.at(["rest_id"]) == .string(id) }),
        let fields = writes.apply(to: raw, account: owner.id).objectValue
      else { throw CommunityPostingError.unavailable }
      var value = fields
      value["__typename"] = .string("Community")
      value["id_str"] = .string(id)
      if value["role"] == .string("Member") {
        value["actions"] = .object([
          "join_action_result": .object([
            "__typename": .string("CommunityJoinActionUnavailable"),
            "reason": .string("ViewerIsMember"),
          ]),
          "leave_action_result": .object(["__typename": .string("CommunityLeaveAction")]),
        ])
      }
      let response: JSONValue = .object(["communityResults": .object(["result": .object(value)])])
      return CommunityPostingContext(
        owner: owner,
        community: try CommunityPostingProtocol.community(
          response, requestedID: id, owner: owner.id),
        membershipIsConfirmed: CommunityPostingProtocol.membershipIsConfirmed(response))
    }
    public func createCommunityPost(
      text: String, target: CommunityDraftTarget, owner: AccountRef,
      beforeSend: @escaping @Sendable () async throws -> Void,
      onDispatched: (@Sendable () -> Void)? = nil
    ) async throws -> PostIdentity {
      let context = try await readCommunity(target.id, owner: owner)
      guard context.membershipIsConfirmed, let threads else {
        throw CommunityPostingError.membershipChanged
      }
      try await beforeSend()
      onDispatched?()
      return await confirmed(
        try await threads.createCommunity(text: text, target: target, owner: owner), owner: owner)
    }
    public func validatePhotoVideoCommunityPublishing(
      target: CommunityDraftTarget, mediaCount: Int, owner: AccountRef
    ) async throws {
      let context = try await readCommunity(target.id, owner: owner)
      guard target.isValid, (2...4).contains(mediaCount), threads != nil,
        context.owner == owner, context.community.id == target.id,
        context.membershipIsConfirmed, context.community.membershipStatus == .member
      else { throw CommunityPostingError.membershipChanged }
    }
    public func createPhotoVideoCommunityPost(
      text: String, target: CommunityDraftTarget, media: [PostMediaEvidence], owner: AccountRef,
      beforeSend: @escaping @Sendable () async throws -> Void,
      onDispatched: (@Sendable () -> Void)? = nil
    ) async throws -> PostIdentity {
      try await validatePhotoVideoCommunityPublishing(
        target: target, mediaCount: media.count, owner: owner)
      guard let threads, MixedMediaIntent.supported(media) else {
        throw CommunityPostingError.unavailable
      }
      try await beforeSend()
      onDispatched?()
      return await confirmed(
        try await threads.createCommunity(
          text: text, target: target, owner: owner, media: media), owner: owner)
    }
    public func createThreadItem(
      text: String, target: DraftTarget, mediaIDs: [String], owner: AccountRef,
      options: DraftPostOptions = .default, onDispatched: (@Sendable () -> Void)? = nil
    )
      async throws -> PostIdentity
    {
      guard options.isDefault, let threads else { throw PublishingError.unavailable }
      try Task.checkCancellation()
      onDispatched?()
      return await confirmed(
        try await threads.createThreadItem(
          text: text, target: target, mediaIDs: mediaIDs, owner: owner,
          options: options, onDispatched: nil), owner: owner)
    }
    public func validatePhotoVideoThreadPublishing(
      target: DraftTarget, parent: ThreadMediaParent?, mediaCount: Int, owner: AccountRef
    ) async throws {
      guard let threads, (2...4).contains(mediaCount) else { throw PublishingError.unavailable }
      switch target {
      case .newPost:
        guard parent == nil else { throw PublishingError.unavailable }
      case .reply(let post):
        guard let parent, parent.confirmation.post == post else {
          throw PublishingError.unavailable
        }
        let detail = try await threads.detail(post, owner: owner)
        guard parent.matches(detail, owner: owner) else { throw PublishingError.unavailable }
      default: throw PublishingError.unavailable
      }
    }
    public func createPhotoVideoThreadItem(
      text: String, target: DraftTarget, parent: ThreadMediaParent?, media: [PostMediaEvidence],
      owner: AccountRef, beforeSend: @escaping @Sendable () async throws -> Void,
      onDispatched: (@Sendable () -> Void)? = nil
    ) async throws -> PostIdentity {
      try await validatePhotoVideoThreadPublishing(
        target: target, parent: parent, mediaCount: media.count, owner: owner)
      guard let threads, MixedMediaIntent.supported(media) else {
        throw PublishingError.unavailable
      }
      try await beforeSend()
      onDispatched?()
      return await confirmed(
        try await threads.createPhotoVideo(
          text: text, target: target, media: media, owner: owner), owner: owner)
    }
    public func validatePhotoVideoPublishing(owner: AccountRef) async throws {
      try Task.checkCancellation()
      guard threads != nil else { throw PublishingError.unavailable }
    }
    public func validatePhotoVideoPublishing(mediaCount: Int, owner: AccountRef) async throws {
      guard (2...4).contains(mediaCount) else { throw PublishingError.unavailable }
      try await validatePhotoVideoPublishing(owner: owner)
    }

    public func createPhotoVideo(text: String, media: [PostMediaEvidence], owner: AccountRef)
      async throws -> PostIdentity
    {
      guard let threads else { throw PublishingError.unavailable }
      return await confirmed(
        try await threads.createPhotoVideo(text: text, media: media, owner: owner), owner: owner)
    }
    public func validatePhotoVideoPublishing(
      target: DraftTarget, mediaCount: Int, owner: AccountRef
    ) async throws {
      try await validatePhotoVideoPublishing(mediaCount: mediaCount, owner: owner)
      guard MixedMediaIntent.supportedTarget(target), let threads else {
        throw PublishingError.unavailable
      }
      switch target {
      case .reply(let post), .quote(let post):
        let detail = try await threads.detail(post, owner: owner)
        guard detail.communityID == nil else { throw PublishingError.unavailable }
      default: break
      }
    }

    public func createPhotoVideo(
      text: String, target: DraftTarget, media: [PostMediaEvidence], owner: AccountRef,
      beforeSend: @escaping @Sendable () async throws -> Void,
      onDispatched: (@Sendable () -> Void)? = nil
    ) async throws -> PostIdentity {
      try await validatePhotoVideoPublishing(target: target, mediaCount: media.count, owner: owner)
      guard let threads else { throw PublishingError.unavailable }
      try await beforeSend()
      onDispatched?()
      return await confirmed(
        try await threads.createPhotoVideo(
          text: text, target: target, media: media, owner: owner), owner: owner)
    }

    public func validatePollPublishing(owner: AccountRef) async throws {
      try Task.checkCancellation()
    }
    public func createPoll(
      text: String, card: CreatedPollCard, owner: AccountRef,
      onDispatched: (@Sendable () -> Void)? = nil
    ) async throws
      -> PostIdentity
    {
      guard card.owner == owner, card.input.isSupported, card.input.choiceImageMediaIDs == nil,
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
        PostLength.remaining(text) >= 0
      else { throw PublishingError.unavailable }
      try Task.checkCancellation()
      onDispatched?()
      try await Task.sleep(for: .milliseconds(300))
      if let threads {
        return await confirmed(
          try await threads.createPoll(text: text, card: card, owner: owner), owner: owner)
      }
      return await confirmed(
        PostIdentity(postID: "8100" + String(UInt32.random(in: 10_000...99_999))), owner: owner)
    }
    public func validateChoiceImagePollPublishing(owner: AccountRef) async throws {
      try Task.checkCancellation()
    }
    public func createChoiceImagePoll(
      text: String, card: CreatedPollCard, owner: AccountRef,
      onDispatched: (@Sendable () -> Void)? = nil
    )
      async throws
      -> PostIdentity
    {
      guard card.owner == owner, card.input.isSupported, card.input.choiceImageMediaIDs != nil,
        card.input.choiceImageMediaIDs?.allSatisfy({ $0.hasPrefix("synthetic-media-") }) == true,
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
        PostLength.remaining(text) >= 0
      else { throw PublishingError.unavailable }
      try Task.checkCancellation()
      onDispatched?()
      try await Task.sleep(for: .milliseconds(300))
      return await confirmed(
        writes.createChoiceImagePost(text: text, card: card, owner: owner), owner: owner)
    }
    public func create(
      text: String, target: DraftTarget, mediaIDs: [String], owner: AccountRef,
      options: DraftPostOptions, onDispatched: (@Sendable () -> Void)?
    ) async throws -> PostIdentity {
      guard options.isDefault else { throw PublishingError.unavailable }
      try Task.checkCancellation()
      onDispatched?()
      if createMode == .postingLimit || createMode == .partialPostingLimit {
        throw RequestFailure.envelope(
          ErrorEnvelope(
            transportStatus: 200, transportFailure: nil,
            serviceErrors: [ServiceError(code: 344)], decodeIssues: [], authMode: .cookie,
            credentialRevision: 1, partialData: createMode == .partialPostingLimit))
      }
      let post = try await createUnobserved(
        text: text, target: target, mediaIDs: mediaIDs, owner: owner)
      if createMode == .loseAcknowledgement { throw URLError(.networkConnectionLost) }
      return await confirmed(post, owner: owner)
    }
    public func create(text: String, target: DraftTarget, mediaIDs: [String], owner: AccountRef)
      async throws -> PostIdentity
    {
      await confirmed(
        try await createUnobserved(text: text, target: target, mediaIDs: mediaIDs, owner: owner),
        owner: owner)
    }
    private func createUnobserved(
      text: String, target: DraftTarget, mediaIDs: [String], owner: AccountRef
    )
      async throws -> PostIdentity
    {
      try await Task.sleep(for: .milliseconds(300))
      guard mediaIDs.allSatisfy({ $0.hasPrefix("synthetic-media-") }) else {
        throw PublishingError.unavailable
      }
      if let threads {
        return try await threads.createPost(
          text: text, target: target, mediaIDs: mediaIDs, owner: owner)
      }
      return PostIdentity(postID: "8100" + String(UInt32.random(in: 10_000...99_999)))
    }
    private func confirmed(_ post: PostIdentity, owner: AccountRef) async -> PostIdentity {
      await onCreated?(post, owner)
      return post
    }
    public func delete(_ post: PostIdentity, owner: AccountRef) async throws {
      try await Task.sleep(for: .milliseconds(300))
      writes.delete(post)
    }
  }
#endif
