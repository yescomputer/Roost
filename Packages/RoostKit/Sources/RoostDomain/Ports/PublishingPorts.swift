public import Foundation
public import RoostIdentity

public typealias QuoteAddress = @Sendable (PostIdentity, AccountRef) async -> URL?

public nonisolated enum PublishingError: Error, Sendable, Equatable {
  case unavailable
  case rejected
}

public enum PublishStage: String, Sendable, Equatable {
  case preparing, uploading, metadata, publishing, verifying
}

/// Local preparation support, shared by the editor and publication coordinator. It does not
/// grant permission to publish or confer account entitlements.
public nonisolated struct PostUploadAvailability: Sendable, Equatable {
  public let gif: Bool
  public let video: Bool

  public init(gif: Bool, video: Bool) {
    self.gif = gif
    self.video = video
  }
}

public nonisolated protocol PhotoMetadataWriting: Sendable {
  func setAltText(_ text: String, mediaID: String, owner: AccountRef) async throws
  func setMetadata(
    altText: String?, warning: [MediaSensitiveWarning], mediaID: String, owner: AccountRef
  ) async throws
  func setGifMetadata(
    altText: String?, origin: UploadedGifOrigin, mediaID: String, owner: AccountRef
  ) async throws
}

extension PhotoMetadataWriting {
  public func setGifMetadata(
    altText: String?, origin: UploadedGifOrigin, mediaID: String, owner: AccountRef
  ) async throws {
    throw PublishingError.unavailable
  }
  public func setMetadata(
    altText: String?, warning: [MediaSensitiveWarning], mediaID: String, owner: AccountRef
  ) async throws {
    guard warning.isEmpty, let altText else { throw PublishingError.unavailable }
    try await setAltText(altText, mediaID: mediaID, owner: owner)
  }
}

/// Explicit caller input. Supported option counts and durations belong to the reviewed profile.
public nonisolated struct PollCardInput: Sendable, Equatable {
  public let labels: [String]
  public let durationMinutes: Int
  public let choiceImageMediaIDs: [String]?
  public init(
    labels: [String], durationMinutes: Int, choiceImageMediaIDs: [String]? = nil
  ) {
    self.labels = labels
    self.durationMinutes = durationMinutes
    self.choiceImageMediaIDs = choiceImageMediaIDs
  }

  public var isSupported: Bool {
    (2...4).contains(labels.count) && PollDuration.supportedMinutes.contains(durationMinutes)
      && labels.allSatisfy { label in
        !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
          && label.utf8.count <= 4096 && label.rangeOfCharacter(from: .newlines) == nil
          && !label.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 })
      }
      && (choiceImageMediaIDs.map { ids in
        ids.count == labels.count
          && ids.allSatisfy { id in
            !id.isEmpty && id.utf8.count <= 256
              && !id.unicodeScalars.contains(where: {
                CharacterSet.whitespacesAndNewlines.union(.controlCharacters).contains($0)
              })
          }
      } ?? true)
  }
}

/// An unpublished card is tied to the exact account session that created it.
public nonisolated struct CreatedPollCard: Sendable, Equatable {
  private let creation: PollCardCreation
  public let input: PollCardInput
  public let owner: AccountRef
  public init(creation: PollCardCreation, input: PollCardInput, owner: AccountRef) {
    self.creation = creation
    self.input = input
    self.owner = owner
  }
  public var cardURI: String { creation.cardURI }
}

public nonisolated protocol PollCardCreating: Sendable {
  func createCard(
    _ input: PollCardInput, owner: AccountRef, onDispatched: @escaping @Sendable () -> Void
  ) async throws -> CreatedPollCard
}

extension PollCardCreating {
  public func createCard(_ input: PollCardInput, owner: AccountRef) async throws -> CreatedPollCard
  {
    try await createCard(input, owner: owner, onDispatched: {})
  }
}

public nonisolated protocol ChoiceImagePollCardCreating: PollCardCreating {
  func validateChoiceImageCard(labels: [String], durationMinutes: Int, owner: AccountRef)
    async throws
}

public nonisolated enum MixedMediaIntent {
  public static func evidence(_ draft: Draft) -> [PostMediaEvidence]? {
    guard supportedTarget(draft.target), draft.threadID == nil, draft.poll == nil,
      PostMediaComposition.classify(draft.attachments) == .photoVideo
    else { return nil }
    return uploadedEvidence(draft.attachments)
  }

  public static func uploadedEvidence(_ attachments: [DraftAttachment]) -> [PostMediaEvidence]? {
    var result: [PostMediaEvidence] = []
    for attachment in attachments {
      guard let upload = attachment.upload, !upload.mediaID.isEmpty else { return nil }
      let video = attachment.contentType?.hasPrefix("video/") == true
      let alt = PhotoAltText.normalized(attachment.altText)
      if let alt {
        guard !video, upload.altText == .confirmed(alt) else { return nil }
      }
      result.append(
        PostMediaEvidence(id: upload.mediaID, kind: video ? .video : .photo, altText: alt))
    }
    return supported(result) ? result : nil
  }

  public static func supportedTarget(_ target: DraftTarget) -> Bool {
    switch target {
    case .newPost: true
    case .reply(let post), .quote(let post): !post.postID.isEmpty
    case .community: false
    }
  }

  public static func supported(_ media: [PostMediaEvidence]) -> Bool {
    (2...4).contains(media.count) && Set(media.map(\.id)).count == media.count
      && media.allSatisfy({ !$0.id.isEmpty })
      && media.filter({ $0.kind == .photo }).count == media.count - 1
      && media.filter({ $0.kind == .video }).count == 1
      && media.filter({ $0.kind == .video }).allSatisfy({ $0.altText == nil })
  }

  public static func matches(
    _ detail: ThreadPostDetail, post: PostIdentity, text: String,
    media: [PostMediaEvidence], author: UserIdentity
  ) -> Bool {
    supported(media) && detail.post == post && detail.author == author
      && detail.communityID == nil
      && detail.parent == nil && detail.replyAuthor == nil && detail.conversation == post
      && detail.quoteEvidence == .null
      && detail.mediaEvidence == media && detail.matches(text: text, mediaIDs: media.map(\.id))
  }

  public static func acceptsParent(
    _ detail: ThreadPostDetail, target: DraftTarget, author: UserIdentity
  ) -> Bool {
    guard detail.managementAvailable, detail.communityID == nil else { return false }
    switch target {
    case .reply(let post): return detail.post == post && detail.author == author
    case .quote(let post): return detail.post == post
    case .newPost, .community: return false
    }
  }

  public static func matches(
    _ detail: ThreadPostDetail, post: PostIdentity, target: DraftTarget, text: String,
    media: [PostMediaEvidence], author: UserIdentity, parent: ThreadPostDetail? = nil
  ) -> Bool {
    guard supported(media), detail.managementAvailable, detail.post == post,
      detail.author == author,
      detail.communityID == nil, detail.mediaEvidence == media,
      detail.matches(text: text, mediaIDs: media.map(\.id))
    else { return false }
    switch target {
    case .newPost:
      return matches(detail, post: post, text: text, media: media, author: author)
    case .reply(let expected):
      guard let parent, acceptsParent(parent, target: target, author: author)
      else { return false }
      return detail.parent == expected && detail.replyAuthor == parent.author
        && detail.conversation == parent.conversation && detail.quoteEvidence == .null
    case .quote(let expected):
      return detail.parent == nil && detail.replyAuthor == nil && detail.conversation == post
        && detail.quoteEvidence == .value(expected)
    case .community: return false
    }
  }
}

public nonisolated enum ThreadMediaIntent {
  public static func evidence(_ draft: Draft) -> [PostMediaEvidence]? {
    guard draft.threadID != nil, draft.poll == nil,
      PostMediaComposition.classify(draft.attachments) == .photoVideo
    else { return nil }
    switch draft.target {
    case .newPost: break
    case .reply(let post) where !post.postID.isEmpty: break
    default: return nil
    }
    return MixedMediaIntent.uploadedEvidence(draft.attachments)
  }
}

public nonisolated struct ThreadMediaParent: Sendable, Equatable {
  public let confirmation: ThreadPostConfirmation
  public let draft: Draft

  public init(confirmation: ThreadPostConfirmation, draft: Draft) throws {
    guard confirmation.itemID == draft.id, draft.threadID != nil,
      confirmation.author.userID == draft.owner.userID,
      draft.revision != nil, !confirmation.post.postID.isEmpty,
      draft.target == (confirmation.parent.map { .reply($0) } ?? .newPost),
      draft.attachments.allSatisfy({ $0.upload != nil })
    else { throw PublishingError.unavailable }
    self.confirmation = confirmation
    self.draft = draft
  }

  public func matches(_ detail: ThreadPostDetail, owner: AccountRef) -> Bool {
    guard draft.owner == owner.id, detail.managementAvailable,
      detail.post == confirmation.post && detail.author == confirmation.author,
      detail.author.userID == owner.id.userID, detail.parent == confirmation.parent,
      detail.replyAuthor == (confirmation.parent == nil ? nil : confirmation.author),
      detail.conversation == confirmation.conversation, detail.quoteEvidence == .null,
      detail.communityID == nil,
      detail.matches(text: draft.text, mediaIDs: draft.attachments.compactMap(\.upload?.mediaID))
    else { return false }
    if PostMediaComposition.classify(draft.attachments) == .photoVideo {
      guard let media = ThreadMediaIntent.evidence(draft), detail.mediaEvidence == media else {
        return false
      }
    }
    return true
  }
}

public nonisolated struct CommunityPostingContext: Sendable, Equatable {
  public let owner: AccountRef
  public let community: CommunitySummary
  public let membershipIsConfirmed: Bool
  public init(owner: AccountRef, community: CommunitySummary, membershipIsConfirmed: Bool) {
    self.owner = owner
    self.community = community
    self.membershipIsConfirmed = membershipIsConfirmed
  }
}

public nonisolated enum CommunityPostingError: Error, Sendable, Equatable {
  case unavailable, membershipChanged, unconfirmed
}

public nonisolated protocol RemoteGifUploading: Sendable {
  func validateSourceGif(owner: AccountRef) async throws
  func uploadSourceGif(_ gif: DraftRemoteGif, owner: AccountRef) async throws -> String
}

public nonisolated enum IntentPostError: Error, Sendable, Equatable {
  case unavailable
  case rejected
}

public nonisolated protocol ThreadPostVerifying: Sendable {
  /// A new network detail, never a cached timeline or the create acknowledgement.
  func detail(_ post: PostIdentity, owner: AccountRef) async throws -> ThreadPostDetail
}

public enum UnsentError: Error, Sendable, Equatable {
  case unavailable, changed, unconfirmed, locked, storage
}

public protocol UnsentPostServing: Sendable {
  func list(_ kind: UnsentKind, owner: AccountRef) async throws -> [UnsentPost]
  func write(
    _ operation: UnsentOperation, content: UnsentContent, expected: [UnsentPost],
    owner: AccountRef, beforeSend: @escaping @Sendable () async throws -> Void,
    onDispatched: @escaping @Sendable () -> Void
  ) async throws -> String?
}

/// Card creation and image-card validation are registered independently from post creation.
public nonisolated struct PollCardCapabilities: Sendable {
  public let creator: any PollCardCreating
  public let choiceImages: (any ChoiceImagePollCardCreating)?

  public init(
    creator: any PollCardCreating, choiceImages: (any ChoiceImagePollCardCreating)? = nil
  ) {
    self.creator = creator
    self.choiceImages = choiceImages
  }
}
