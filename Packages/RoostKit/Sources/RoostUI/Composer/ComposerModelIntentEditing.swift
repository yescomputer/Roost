public import Foundation
public import RoostDomain
public import RoostIdentity
import RoostText

extension ComposerModel {
  /// One reviewed shape at a time: photo tags, a GIF from X's search, another post's video.
  public var creationIntent: DraftCreationIntent {
    if videoSource != nil { return .sourceVideo }
    if attachments.contains(where: { $0.isRemote }) { return .remoteGif }
    if attachments.contains(where: { !$0.tags.isEmpty }) { return .taggedPhotos }
    return .plain
  }

  public var hasUnsupportedMediaIntents: Bool {
    [
      videoSource != nil, attachments.contains(where: { $0.isRemote }),
      attachments.contains(where: { !$0.tags.isEmpty }),
    ].filter { $0 }.count > 1
  }

  /// Tags were observed on an ordinary new photo post. A reply, quote, community post, thread
  /// item, poll or another intent therefore keeps the action closed.
  public var taggingAvailable: Bool {
    guard target == .newPost, poll == nil, videoSource == nil, !isThreadItem,
      !mediaIntentLocked, !editingMedia, !handedOffToThread, postState != .posting, !importing,
      !selectingAttachments, !checkingPublication, saveState != .saving
    else { return false }
    return attachments.contains { $0.canTagPeople }
  }

  public func canTagPeople(_ id: UUID) -> Bool {
    taggingAvailable && attachments.contains { $0.id == id && $0.canTagPeople }
  }

  public static let maximumTagsPerPhoto = 10

  /// A person X marked as unable to be tagged cannot be added by any caller, not only by the
  /// picker. An unknown eligibility is not permission either.
  public func addTag(_ user: TypeaheadUser, to id: UUID) {
    guard canTagPeople(id), user.mediaTagging == true,
      let index = attachments.firstIndex(where: { $0.id == id }),
      let tagged = MediaTaggedUser(user: user.id, name: user.name, username: user.username),
      attachments[index].tags.count < Self.maximumTagsPerPhoto,
      !attachments[index].tags.contains(where: { $0.user == user.id })
    else { return }
    attachments[index].taggedUsers = attachments[index].tags + [tagged]
    edited = true
  }

  public func removeTag(_ userID: UserIdentity, from id: UUID) {
    guard !mediaIntentLocked, postState != .posting,
      let index = attachments.firstIndex(where: { $0.id == id }),
      attachments[index].tags.contains(where: { $0.user == userID })
    else { return }
    attachments[index].taggedUsers = attachments[index].tags.filter { $0.user != userID }
    edited = true
  }

  public func tags(for id: UUID) -> [MediaTaggedUser] {
    attachments.first { $0.id == id }?.tags ?? []
  }

  /// A GIF chosen from X's own search replaces the attachment list: the reviewed upload form is
  /// one animation, and no photo, video or poll was observed with it.
  @discardableResult public func attachRemoteGif(_ gif: DraftRemoteGif) -> Bool {
    guard target == .newPost, !isThreadItem, poll == nil, videoSource == nil,
      !mediaIntentLocked, !editingMedia, !handedOffToThread, postState != .posting, !importing,
      !selectingAttachments, !checkingPublication, saveState != .saving,
      attachments.allSatisfy({ !$0.isRemote })
    else { return false }
    for attachment in attachments { removeUnsavedCopy(attachment) }
    attachments = [
      DraftAttachment(remoteGif: gif, altText: PhotoAltText.normalized(gif.originalAltText))
    ]
    edited = true
    return true
  }

  public func removeRemoteGif() {
    guard !mediaIntentLocked, !handedOffToThread, postState != .posting,
      let gif = attachments.first(where: { $0.isRemote })
    else { return }
    attachments.removeAll { $0.id == gif.id }
    edited = true
  }

  public var gifAltText: String? {
    attachments.first { $0.isRemote }?.altText
  }

  public var remoteGif: DraftAttachment? {
    attachments.first { $0.isRemote }
  }

  /// The observed GIF metadata always stated a description, so an empty field is an invalid
  /// input rather than something to rewrite silently.
  public func setGifAltText(_ text: String) {
    guard let index = attachments.firstIndex(where: { $0.isRemote }),
      !mediaIntentLocked, !handedOffToThread, postState != .posting
    else { return }
    let next = PhotoAltText.normalized(text)
    guard attachments[index].altText != next else { return }
    attachments[index].altText = next
    edited = true
  }

  /// True when this draft can carry another post's video: a new post with no media, poll,
  /// tags or GIF, and no declaration the observation did not cover.
  public var canAttachVideoSource: Bool {
    target == .newPost && !isThreadItem && poll == nil && attachments.isEmpty
      && options.isDefault && !mediaIntentLocked && !editingMedia && !handedOffToThread
      && postState != .posting
      && !importing && !selectingAttachments && !checkingPublication && saveState != .saving
  }

  @discardableResult public func attachVideoSource(_ source: DraftVideoSource) -> Bool {
    guard canAttachVideoSource else { return false }
    videoSource = source
    edited = true
    return true
  }

  public func removeVideoSource() {
    guard !mediaIntentLocked, !handedOffToThread, postState != .posting, videoSource != nil else {
      return
    }
    videoSource = nil
    edited = true
  }
}
