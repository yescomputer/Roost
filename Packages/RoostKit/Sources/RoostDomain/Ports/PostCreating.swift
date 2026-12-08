public import RoostIdentity

/// Explicit creation shape sent through `PostCreating`.
public nonisolated enum PostCreation: Sendable {
  case standard(text: String, target: DraftTarget, mediaIDs: [String], options: DraftPostOptions)
  case threadItem(text: String, target: DraftTarget, mediaIDs: [String], options: DraftPostOptions)
  case poll(text: String, card: CreatedPollCard)
  case choiceImagePoll(text: String, card: CreatedPollCard)
  case mixedMedia(text: String, target: DraftTarget, media: [PostMediaEvidence])
  case mixedMediaThreadItem(
    text: String, target: DraftTarget, parent: ThreadMediaParent?, media: [PostMediaEvidence])
  case community(text: String, target: CommunityDraftTarget)
  case communityMedia(text: String, target: CommunityDraftTarget, media: [PostMediaEvidence])
  case intent(
    DraftCreationIntent, text: String, target: DraftTarget, media: [PostMediaEvidence],
    videoSource: DraftVideoSource?)
}

/// Pre-send validation checks dispatched through `PostCreating`.
public nonisolated enum PostCreationValidation: Sendable {
  case poll
  case choiceImagePoll
  case mixedMedia(target: DraftTarget, mediaCount: Int)
  case mixedMediaThreadItem(target: DraftTarget, parent: ThreadMediaParent?, mediaCount: Int)
  case communityMedia(target: CommunityDraftTarget, mediaCount: Int)
  case intent(
    DraftCreationIntent, target: DraftTarget, mediaCount: Int, videoSource: DraftVideoSource?)
  case intentTargets(
    DraftCreationIntent, target: DraftTarget, attachments: [DraftAttachment],
    videoSource: DraftVideoSource?)
}

/// Explicit capability bits advertised by a `PostCreating` implementation.
public nonisolated struct PostCreationCapabilities: OptionSet, Sendable, Equatable {
  public let rawValue: UInt32
  public init(rawValue: UInt32) { self.rawValue = rawValue }

  public static let standard = Self(rawValue: 1 << 0)
  public static let threadItem = Self(rawValue: 1 << 1)
  public static let poll = Self(rawValue: 1 << 2)
  public static let choiceImagePoll = Self(rawValue: 1 << 3)
  public static let mixedMedia = Self(rawValue: 1 << 4)
  public static let mixedMediaThreadItem = Self(rawValue: 1 << 5)
  public static let community = Self(rawValue: 1 << 6)
  public static let communityMedia = Self(rawValue: 1 << 7)
  public static let intent = Self(rawValue: 1 << 8)
}

/// Unified post-creation port covering validation, single-attempt creation confirmed by the
/// returned post, and community posting context reads.
/// `onDispatched` is non-optional so every creation shape reports transport dispatch to the
/// coordinator's claim fence without silent swallowing.
public nonisolated protocol PostCreating: Sendable {
  var capabilities: PostCreationCapabilities { get }
  func validate(_ validation: PostCreationValidation, owner: AccountRef) async throws
  func create(
    _ request: PostCreation,
    owner: AccountRef,
    beforeSend: @escaping @Sendable () async throws -> Void,
    onDispatched: @escaping @Sendable () -> Void
  ) async throws -> PostIdentity
  func readCommunity(_ id: String, owner: AccountRef) async throws -> CommunityPostingContext
}

extension PostCreating {
  public var communityPublishingAvailable: Bool { capabilities.contains(.community) }
  public var communityMediaPublishingAvailable: Bool { capabilities.contains(.communityMedia) }

  public func validate(_ validation: PostCreationValidation, owner: AccountRef) async throws {
    switch validation {
    case .intentTargets:
      return
    case .communityMedia:
      throw CommunityPostingError.unavailable
    default:
      throw PublishingError.unavailable
    }
  }

  public func readCommunity(_ id: String, owner: AccountRef) async throws -> CommunityPostingContext
  {
    throw CommunityPostingError.unavailable
  }
}
