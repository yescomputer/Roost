import Foundation
import RoostIdentity
import RoostText

/// Shared pure draft-shape validation used by both `ComposerModel` and `PublishCoordinator`
/// so editor eligibility and coordinator preflight enforce one set of rules.
public nonisolated struct PublicationPlan: Sendable, Equatable {
  public nonisolated enum Issue: Hashable, Sendable {
    case mixedMediaWithOptions
    case disallowedMediaPolicy
    case mixedMediaWithPoll
    case videoUploaderUnavailable
    case gifUploaderUnavailable
    case communityRequiresText
    case textTooLong
    case invalidNonPlainIntent
    case invalidRemoteGif
    case unsupportedLocalGifShape
    case unsupportedVideoShape
    case unsupportedCreationOptions
    case unsupportedReplyAudience
    case altTextTooLong
    case emptyContent
  }

  public let isMixedMedia: Bool
  public let isReplyTarget: Bool
  public let isCommunityDraft: Bool
  public let creationOptionsSupported: Bool
  public let replyAudienceSupported: Bool
  public let hasMixedAnimatedAttachments: Bool
  public let remainingCharacters: Int
  public let issues: Set<Issue>

  public var isValidForPublish: Bool { issues.isEmpty }

  public static func evaluate(
    text: String,
    target: DraftTarget,
    attachments: [DraftAttachment],
    poll: DraftPoll?,
    options: DraftPostOptions,
    videoSource: DraftVideoSource?,
    creationIntent: DraftCreationIntent,
    hasUnsupportedMediaIntents: Bool,
    isThreadItem: Bool,
    allowsThreadRootOptions: Bool,
    mediaPolicy: PostMediaPolicy,
    hasAnimatedUploader: Bool,
    hasVideoUploader: Bool
  ) -> PublicationPlan {
    let isMixedMedia = PostMediaComposition.classify(attachments) == .photoVideo
    let isReplyTarget = Self.isReplyTarget(target)
    let isCommunityDraft = target.communityDestination != nil
    let creationOptionsSupported = Self.creationOptionsSupported(
      isCommunityDraft: isCommunityDraft, hasPoll: poll != nil, isMixedMedia: isMixedMedia,
      isThreadItem: isThreadItem, allowsThreadRootOptions: allowsThreadRootOptions)
    let replyAudienceSupported = creationOptionsSupported && !isReplyTarget
    let hasMixedAnimatedAttachments = Self.hasMixedAnimatedAttachments(
      attachments, target: target, mediaPolicy: mediaPolicy)
    let remainingCharacters = PostLength.remaining(videoSource?.compose(text) ?? text)
    let trimmedEmpty = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

    var issues: Set<Issue> = []
    if isMixedMedia, !options.isDefault { issues.insert(.mixedMediaWithOptions) }
    if !mediaPolicy.permits(attachments, target: target) { issues.insert(.disallowedMediaPolicy) }
    if isMixedMedia {
      if poll != nil { issues.insert(.mixedMediaWithPoll) }
      if !hasVideoUploader { issues.insert(.videoUploaderUnavailable) }
    }
    if isCommunityDraft, trimmedEmpty { issues.insert(.communityRequiresText) }
    if remainingCharacters < 0 { issues.insert(.textTooLong) }
    if trimmedEmpty && attachments.isEmpty && videoSource == nil { issues.insert(.emptyContent) }
    if !options.isDefault && !creationOptionsSupported {
      issues.insert(.unsupportedCreationOptions)
    }
    if options.reply != .everyone && !replyAudienceSupported {
      issues.insert(.unsupportedReplyAudience)
    }
    if attachments.contains(where: { PhotoAltText.remaining($0.altText) < 0 }) {
      issues.insert(.altTextTooLong)
    }
    if hasUnsupportedMediaIntents || creationIntent != .plain {
      if isMixedMedia || poll != nil || !options.isDefault || isThreadItem || target != .newPost
        || videoSource?.post.postID.isEmpty == true
      {
        issues.insert(.invalidNonPlainIntent)
      }
      if creationIntent == .remoteGif {
        // The description is optional, as X's own picker leaves it.
        let validRemoteGif = attachments.count == 1 && attachments[0].remoteGif != nil
        if !validRemoteGif { issues.insert(.invalidRemoteGif) }
      }
    }
    if attachments.contains(where: { $0.contentType == "image/gif" && !$0.isRemote }) {
      if attachments.count != 1 { issues.insert(.unsupportedLocalGifShape) }
      if !hasAnimatedUploader { issues.insert(.gifUploaderUnavailable) }
    }
    if attachments.contains(where: { $0.contentType?.hasPrefix("video/") == true }) {
      if !isMixedMedia && attachments.count != 1 { issues.insert(.unsupportedVideoShape) }
      if !hasVideoUploader { issues.insert(.videoUploaderUnavailable) }
    }

    return PublicationPlan(
      isMixedMedia: isMixedMedia,
      isReplyTarget: isReplyTarget,
      isCommunityDraft: isCommunityDraft,
      creationOptionsSupported: creationOptionsSupported,
      replyAudienceSupported: replyAudienceSupported,
      hasMixedAnimatedAttachments: hasMixedAnimatedAttachments,
      remainingCharacters: remainingCharacters,
      issues: issues
    )
  }

  /// Whether the draft's shape allows a reply audience and content disclosures. It does not
  /// depend on the text, so option controls can read it without measuring the post.
  public static func creationOptionsSupported(
    target: DraftTarget, poll: DraftPoll?, attachments: [DraftAttachment], isThreadItem: Bool,
    allowsThreadRootOptions: Bool
  ) -> Bool {
    creationOptionsSupported(
      isCommunityDraft: target.communityDestination != nil, hasPoll: poll != nil,
      isMixedMedia: PostMediaComposition.classify(attachments) == .photoVideo,
      isThreadItem: isThreadItem, allowsThreadRootOptions: allowsThreadRootOptions)
  }

  /// A reply audience additionally needs a target other than a reply. Text-independent.
  public static func replyAudienceSupported(
    target: DraftTarget, poll: DraftPoll?, attachments: [DraftAttachment], isThreadItem: Bool,
    allowsThreadRootOptions: Bool
  ) -> Bool {
    !isReplyTarget(target)
      && creationOptionsSupported(
        target: target, poll: poll, attachments: attachments, isThreadItem: isThreadItem,
        allowsThreadRootOptions: allowsThreadRootOptions)
  }

  /// A GIF or video combined with other attachments in a shape the media policy refuses.
  public static func hasMixedAnimatedAttachments(
    _ attachments: [DraftAttachment], target: DraftTarget, mediaPolicy: PostMediaPolicy
  ) -> Bool {
    attachments.contains(where: {
      $0.contentType == "image/gif" || $0.contentType?.hasPrefix("video/") == true
    }) && attachments.count != 1 && !mediaPolicy.permits(attachments, target: target)
  }

  private static func isReplyTarget(_ target: DraftTarget) -> Bool {
    if case .reply = target { true } else { false }
  }

  private static func creationOptionsSupported(
    isCommunityDraft: Bool, hasPoll: Bool, isMixedMedia: Bool, isThreadItem: Bool,
    allowsThreadRootOptions: Bool
  ) -> Bool {
    !isCommunityDraft && !hasPoll && (!isThreadItem || allowsThreadRootOptions) && !isMixedMedia
  }

  public static func evaluate(
    draft: Draft,
    isThreadItem: Bool,
    allowsThreadRootOptions: Bool = false,
    mediaPolicy: PostMediaPolicy,
    hasAnimatedUploader: Bool,
    hasVideoUploader: Bool
  ) -> PublicationPlan {
    evaluate(
      text: draft.text,
      target: draft.target,
      attachments: draft.attachments,
      poll: draft.poll,
      options: draft.options,
      videoSource: draft.videoSource,
      creationIntent: draft.creationIntent,
      hasUnsupportedMediaIntents: draft.hasUnsupportedMediaIntents,
      isThreadItem: isThreadItem,
      allowsThreadRootOptions: allowsThreadRootOptions,
      mediaPolicy: mediaPolicy,
      hasAnimatedUploader: hasAnimatedUploader,
      hasVideoUploader: hasVideoUploader
    )
  }
}
