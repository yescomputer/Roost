public import RoostIdentity

public nonisolated enum CommunityMediaIntent {
  public static func evidence(_ draft: Draft) -> [PostMediaEvidence]? {
    guard let target = draft.target.communityDestination, target.isValid,
      draft.threadID == nil, draft.poll == nil,
      PostMediaComposition.classify(draft.attachments) == .photoVideo
    else { return nil }
    return MixedMediaIntent.uploadedEvidence(draft.attachments)
  }

  public static func matches(
    _ detail: ThreadPostDetail, post: PostIdentity, text: String,
    target: CommunityDraftTarget, media: [PostMediaEvidence], owner: AccountRef
  ) -> Bool {
    target.isValid && MixedMediaIntent.supported(media) && detail.managementAvailable
      && detail.post == post
      && detail.author == UserIdentity(provider: owner.id.provider, userID: owner.id.userID)
      && detail.communityID == target.id
      && detail.parent == nil && detail.replyAuthor == nil && detail.conversation == post
      && detail.quoteEvidence == .null && detail.mediaEvidence == media
      && detail.matches(text: text, mediaIDs: media.map(\.id))
  }
}

/// The observed tagged-photo, GIF and Post Video evidence a detail must reproduce.
public nonisolated enum IntentPostIntent {
  public static func supported(_ intent: DraftCreationIntent) -> Bool {
    intent != .plain
  }

  public static func media(_ draft: Draft) -> [PostMediaEvidence]? {
    switch draft.creationIntent {
    case .taggedPhotos:
      var result: [PostMediaEvidence] = []
      for attachment in draft.attachments {
        guard let upload = attachment.upload, !upload.mediaID.isEmpty else { return nil }
        guard attachment.context == .photo else { return nil }
        let alt = PhotoAltText.normalized(attachment.altText)
        if let alt {
          guard upload.altText == .confirmed(alt) else { return nil }
        }
        result.append(
          PostMediaEvidence(
            id: upload.mediaID, kind: .photo, altText: alt,
            taggedPeople: attachment.taggedUsers.map {
              $0.map { PostMediaTag(userID: $0.user.userID, username: $0.username) }
            }))
      }
      return (1...4).contains(result.count) ? result : nil
    case .remoteGif:
      guard let attachment = draft.remoteGif, let upload = attachment.upload,
        !upload.mediaID.isEmpty
      else { return nil }
      let alt = PhotoAltText.normalized(attachment.altText)
      guard let alt, upload.altText == .confirmed(alt) else { return nil }
      return [PostMediaEvidence(id: upload.mediaID, kind: .animatedGIF, altText: alt)]
    case .sourceVideo:
      return []
    case .plain:
      return nil
    }
  }

  /// The exact text the reviewed create sends. Post Video appends its source address.
  public static func wireText(_ draft: Draft) -> String {
    draft.videoSource?.compose(draft.text) ?? draft.text
  }

  public static func matches(
    _ detail: ThreadPostDetail, intent: DraftCreationIntent, post: PostIdentity, text: String,
    media: [PostMediaEvidence], videoSource: DraftVideoSource?, author: UserIdentity
  ) -> Bool {
    guard detail.managementAvailable, detail.post == post, detail.author == author,
      detail.communityID == nil, detail.parent == nil, detail.replyAuthor == nil,
      detail.conversation == post, detail.quoteEvidence == .null
    else { return false }
    switch intent {
    case .taggedPhotos:
      guard let stated = detail.mediaEvidence, stated.count == media.count else { return false }
      for (index, expected) in media.enumerated() {
        let actual = stated[index]
        guard actual.id == expected.id, actual.kind == .photo,
          actual.altText == expected.altText,
          (actual.taggedPeople ?? []) == (expected.taggedPeople ?? []),
          actual.videoSource == nil
        else { return false }
      }
      return detail.mediaIDs == media.map(\.id)
        && detail.matches(text: text, mediaIDs: media.map(\.id))
    case .remoteGif:
      guard let item = media.first, detail.mediaIDs == [item.id],
        let stated = detail.mediaEvidence?.first, stated.kind == .animatedGIF,
        let alt = item.altText, stated.altText == alt
      else { return false }
      return detail.matches(text: text, mediaIDs: [item.id])
    case .sourceVideo:
      guard let videoSource, let stated = detail.mediaEvidence, stated.count == 1,
        let only = stated.first, only.kind == .video,
        only.videoSource
          == PostMediaEvidence.VideoSource(
            postID: videoSource.post.postID, authorID: videoSource.author.userID)
      else { return false }
      return detail.mediaIDs == [only.id]
        && detail.matches(text: text, mediaIDs: [only.id])
    case .plain:
      return false
    }
  }
}

extension DraftAttachment {
  enum Context {
    case photo, video
  }
  var context: Context? {
    if contentType?.hasPrefix("video/") == true { return .video }
    if contentType?.hasPrefix("image/") == true { return .photo }
    return nil
  }
}
