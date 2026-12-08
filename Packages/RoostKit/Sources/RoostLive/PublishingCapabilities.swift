public import RoostDomain
public import RoostIdentity

extension LivePostPublisher {
  /// Advertises adapter support; account rights and enabled contracts remain enforced per call.
  public var capabilities: PostCreationCapabilities {
    var set: PostCreationCapabilities = [
      .standard, .threadItem, .mixedMedia, .mixedMediaThreadItem,
      .poll, .choiceImagePoll, .intent,
    ]
    if communityPublishingAvailable { set.insert(.community) }
    if communityMediaPublishingAvailable { set.insert(.communityMedia) }
    return set
  }

  public func validate(_ validation: PostCreationValidation, owner: AccountRef) async throws {
    switch validation {
    case .poll:
      try await validatePollPublishing(owner: owner)
    case .choiceImagePoll:
      try await validateChoiceImagePollPublishing(owner: owner)
    case .mixedMedia(let target, let mediaCount):
      try await validatePhotoVideoPublishing(target: target, mediaCount: mediaCount, owner: owner)
    case .mixedMediaThreadItem(let target, let parent, let mediaCount):
      try await validatePhotoVideoThreadPublishing(
        target: target, parent: parent, mediaCount: mediaCount, owner: owner)
    case .communityMedia(let target, let mediaCount):
      try await validatePhotoVideoCommunityPublishing(
        target: target, mediaCount: mediaCount, owner: owner)
    case .intent(let intent, let target, let mediaCount, let videoSource):
      try await validateIntentPublishing(
        intent: intent, target: target, mediaCount: mediaCount, videoSource: videoSource,
        owner: owner)
    case .intentTargets(let intent, let target, let attachments, let videoSource):
      try await validateIntentTargets(
        intent: intent, target: target, attachments: attachments, videoSource: videoSource,
        owner: owner)
    }
  }

  public func create(
    _ request: PostCreation,
    owner: AccountRef,
    beforeSend: @escaping @Sendable () async throws -> Void,
    onDispatched: @escaping @Sendable () -> Void
  ) async throws -> PostIdentity {
    switch request {
    case .standard(let text, let target, let mediaIDs, let options):
      try await beforeSend()
      return try await create(
        text: text, target: target, mediaIDs: mediaIDs, owner: owner,
        options: options, onDispatched: onDispatched)
    case .threadItem(let text, let target, let mediaIDs, let options):
      try await beforeSend()
      return try await createThreadItem(
        text: text, target: target, mediaIDs: mediaIDs, owner: owner,
        options: options, onDispatched: onDispatched)
    case .poll(let text, let card):
      try await beforeSend()
      return try await createPoll(text: text, card: card, owner: owner, onDispatched: onDispatched)
    case .choiceImagePoll(let text, let card):
      try await beforeSend()
      return try await createChoiceImagePoll(
        text: text, card: card, owner: owner, onDispatched: onDispatched)
    case .mixedMedia(let text, let target, let media):
      return try await createPhotoVideo(
        text: text, target: target, media: media, owner: owner,
        beforeSend: beforeSend, onDispatched: onDispatched)
    case .mixedMediaThreadItem(let text, let target, let parent, let media):
      return try await createPhotoVideoThreadItem(
        text: text, target: target, parent: parent, media: media, owner: owner,
        beforeSend: beforeSend, onDispatched: onDispatched)
    case .community(let text, let target):
      return try await createCommunityPost(
        text: text, target: target, owner: owner,
        beforeSend: beforeSend, onDispatched: onDispatched)
    case .communityMedia(let text, let target, let media):
      return try await createPhotoVideoCommunityPost(
        text: text, target: target, media: media, owner: owner,
        beforeSend: beforeSend, onDispatched: onDispatched)
    case .intent(let intent, let text, let target, let media, let videoSource):
      return try await createIntent(
        intent: intent, text: text, target: target, media: media, videoSource: videoSource,
        owner: owner, beforeSend: beforeSend, onDispatched: onDispatched)
    }
  }
}

extension LivePollCardCreator {
  public var cardCapabilities: PollCardCapabilities {
    PollCardCapabilities(creator: self, choiceImages: self)
  }
}
