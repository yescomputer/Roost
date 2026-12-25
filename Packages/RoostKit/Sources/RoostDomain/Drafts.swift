public import Foundation
public import RoostIdentity

/// Where a draft will be sent. Targets keep opaque remote identities.
public enum DraftTarget: Sendable, Equatable, Codable {
  case newPost
  case reply(PostIdentity)
  case quote(PostIdentity)
  case community(CommunityDraftTarget)

  public var communityDestination: CommunityDraftTarget? {
    if case .community(let target) = self { target } else { nil }
  }
}

/// A content-warning category observed on the official attachment editor. The wire values are
/// the ones X wrote to `sensitive_media_warning`; the order is the editor's display order.
public enum MediaSensitiveWarning: String, Sendable, Equatable, Codable, CaseIterable,
  Identifiable
{
  case adultContent = "adult_content"
  case graphicViolence = "graphic_violence"
  case other
  public var id: String { rawValue }

  public static func ordered(_ values: some Sequence<MediaSensitiveWarning>)
    -> [MediaSensitiveWarning]
  {
    let set = Set(values)
    return allCases.filter(set.contains)
  }
}

/// The metadata request and the create request are separate writes. A value is recorded before
/// its request, so a changed warning after an uncertain publication never reuses old metadata.
public enum UploadedWarning: Sendable, Equatable, Codable {
  case pending([MediaSensitiveWarning])
  case confirmed([MediaSensitiveWarning])
  public var warnings: [MediaSensitiveWarning] {
    switch self {
    case .pending(let values), .confirmed(let values): values
    }
  }
}

/// A finished upload recorded on its attachment, so a retried publish does not upload again.
public struct UploadedMedia: Sendable, Equatable, Codable {
  public let mediaID: String
  public let byteCount: Int
  public let sha256: String
  public let uploadedAt: Date
  /// The attempted description is persisted before its request. An unconfirmed request may
  /// still have reached X; editing it must not silently reuse media with that old description.
  public var altText: UploadedAltText?
  /// The content-warning intent bound to this media. Nil is an older receipt with no warning.
  public var warning: UploadedWarning?
  /// The GIF provider origin X's upload answered for. Nil for a local file upload.
  public var gifOrigin: UploadedGifOrigin?
  public let category: String?
  public init(
    mediaID: String, byteCount: Int, sha256: String, uploadedAt: Date,
    altText: UploadedAltText? = nil, category: String? = nil,
    warning: UploadedWarning? = nil, gifOrigin: UploadedGifOrigin? = nil
  ) {
    self.mediaID = mediaID
    self.byteCount = byteCount
    self.sha256 = sha256
    self.uploadedAt = uploadedAt
    self.altText = altText
    self.category = category
    self.warning = warning
    self.gifOrigin = gifOrigin
  }
}

/// The provider origin written with a server-pulled GIF's metadata. It is bound to the media
/// the upload answered, so a reused upload cannot describe a different GIF.
public struct UploadedGifOrigin: Sendable, Equatable, Codable {
  public let provider: GifProvider
  public let assetID: String
  public init(provider: GifProvider, assetID: String) {
    self.provider = provider
    self.assetID = assetID
  }
}

public enum UploadedAltText: Sendable, Equatable, Codable {
  case pending(String)
  case confirmed(String)

  public var text: String {
    switch self {
    case .pending(let text), .confirmed(let text): text
    }
  }
}

/// A reference to a copied attachment. The file itself lives in the account's attachment
/// directory; the reference never points at a picker's temporary URL.
public struct DraftAttachment: Sendable, Equatable, Codable, Identifiable {
  public let id: UUID
  public let relativePath: String
  public let contentType: String?
  public let byteCount: Int?
  public var altText: String?
  public var upload: UploadedMedia?
  public var edit: DraftMediaEdit?
  /// Selected content-warning categories; nil in payloads written before this field existed.
  public var warnings: [MediaSensitiveWarning]?
  /// People tagged on a photo, in the order the editor added them. Nil is "not stated"; the
  /// photographed attachment's own identity keeps the tags bound to the same media.
  public var taggedUsers: [MediaTaggedUser]?
  /// A GIF chosen from X's own search. It has no local file, so `relativePath` is empty.
  public var remoteGif: DraftRemoteGif?
  public var sensitiveWarnings: [MediaSensitiveWarning] {
    MediaSensitiveWarning.ordered(warnings ?? [])
  }
  public mutating func setWarnings(_ values: [MediaSensitiveWarning]) {
    warnings = MediaSensitiveWarning.ordered(values)
  }
  /// A remote GIF has no account-owned file; every other attachment does.
  public var isRemote: Bool { remoteGif != nil }
  public var tags: [MediaTaggedUser] { taggedUsers ?? [] }
  /// Tags apply to photos only, as observed; other kinds and remote GIFs stay untaggable.
  public var canTagPeople: Bool {
    guard !isRemote else { return false }
    return ["image/jpeg", "image/png", "image/heic", "image/heif"].contains(contentType ?? "")
  }
  public init(
    id: UUID = UUID(), relativePath: String, contentType: String?, byteCount: Int?,
    upload: UploadedMedia? = nil, altText: String? = nil, edit: DraftMediaEdit? = nil,
    warnings: [MediaSensitiveWarning]? = nil, taggedUsers: [MediaTaggedUser]? = nil,
    remoteGif: DraftRemoteGif? = nil
  ) {
    self.id = id
    self.relativePath = relativePath
    self.contentType = contentType
    self.byteCount = byteCount
    self.upload = upload
    self.altText = altText
    self.edit = edit
    self.warnings = warnings
    self.taggedUsers = taggedUsers
    self.remoteGif = remoteGif
  }
  /// A server-pulled GIF: no file, the observed GIF content type and the provider origin.
  public init(id: UUID = UUID(), remoteGif: DraftRemoteGif, altText: String?) {
    self.init(
      id: id, relativePath: "", contentType: "image/gif", byteCount: nil, altText: altText,
      remoteGif: remoteGif)
  }
}

/// The creation options that change the CreateTweet body. Replies, quotes and a thread's first
/// item carry all three; unobserved combinations are refused before a write.
public struct DraftPostOptions: Sendable, Equatable, Codable {
  public var reply: ReplyPermission
  public var madeWithAI: Bool
  public var paidPartnership: Bool
  public init(
    reply: ReplyPermission = .everyone, madeWithAI: Bool = false, paidPartnership: Bool = false
  ) {
    self.reply = reply
    self.madeWithAI = madeWithAI
    self.paidPartnership = paidPartnership
  }
  public static let `default` = DraftPostOptions()

  public var disclosure: ContentDisclosure {
    ContentDisclosure(paidPromotion: paidPartnership, aiGeneratedMedia: madeWithAI)
  }
  public var isDefault: Bool {
    reply == .everyone && !madeWithAI && !paidPartnership
  }
  /// The wire shape for a reply audience; Everyone omits the object at creation.
  public var creationControl: JSONValue? {
    guard let mode = reply.creationMode else { return nil }
    return .object(["mode": .string(mode)])
  }
  /// The post-hoc write kind, mirroring X: Remove uses the delete route only when nothing stays.
  public enum DisclosureChange: Sendable, Equatable {
    case add(ContentDisclosure)
    case delete
  }
  public static func disclosureChange(to desired: ContentDisclosure) -> DisclosureChange {
    if desired.isEmpty { return .delete }
    return .add(desired)
  }
}

/// Unpublished text-poll intent. Choice identity survives edits and reopening; its position
/// determines the wire slot only when publishing. Incomplete options can still be saved.
public struct DraftPoll: Sendable, Equatable, Codable {
  public struct Choice: Sendable, Equatable, Codable, Identifiable {
    public let id: UUID
    public var label: String
    public var image: DraftAttachment?
    public init(id: UUID = UUID(), label: String, image: DraftAttachment? = nil) {
      self.id = id
      self.label = label
      self.image = image
    }
  }

  public var choices: [Choice]
  public var durationMinutes: Int
  /// Nil preserves legacy text encoding. Removing the last image does not erase image intent.
  public var imageIntent: Bool?
  public var isImagePoll: Bool { imageIntent == true || choices.contains { $0.image != nil } }
  public init(choices: [Choice], durationMinutes: Int, imageIntent: Bool? = nil) {
    self.choices = choices
    self.durationMinutes = durationMinutes
    self.imageIntent = imageIntent
  }
}

/// A confirmed unpublished poll card persisted on a draft so cancellation, text-only edits,
/// or process restart reuse the created card URI instead of issuing duplicate card creations.
public struct PreparedPollCard: Sendable, Equatable, Codable {
  public let owner: AccountRef
  public let labels: [String]
  public let durationMinutes: Int
  public let choiceImageMediaIDs: [String]?
  public let cardURI: String
  public let createdAt: Date

  public init(
    owner: AccountRef, labels: [String], durationMinutes: Int,
    choiceImageMediaIDs: [String]?, cardURI: String, createdAt: Date = Date()
  ) {
    self.owner = owner
    self.labels = labels
    self.durationMinutes = durationMinutes
    self.choiceImageMediaIDs = choiceImageMediaIDs
    self.cardURI = cardURI
    self.createdAt = createdAt
  }

  public func matches(_ input: PollCardInput, owner: AccountRef, now: Date = Date()) -> Bool {
    self.owner == owner
      && labels == input.labels
      && durationMinutes == input.durationMinutes
      && choiceImageMediaIDs == input.choiceImageMediaIDs
      && !cardURI.isEmpty
      && now.timeIntervalSince(createdAt) >= 0
      && now.timeIntervalSince(createdAt) < 3600
  }
}

/// A durable user draft. The revision changes on every save and guards concurrent edits.
public struct Draft: Sendable, Equatable, Identifiable {
  public let id: UUID
  public let owner: AccountID
  public var target: DraftTarget
  public var text: String
  public var attachments: [DraftAttachment]
  public var poll: DraftPoll?
  /// Creation choices beyond text and media; persisted with the draft.
  public var options: DraftPostOptions
  /// The other post's video this draft attaches (Post Video). Nil keeps the ordinary shapes.
  public var videoSource: DraftVideoSource?
  public var unsent: UnsentPublication?
  public var allAttachments: [DraftAttachment] {
    attachments + (poll?.choices.compactMap(\.image) ?? [])
  }

  public mutating func updateAttachment(_ value: DraftAttachment) {
    if let index = attachments.firstIndex(where: {
      $0.id == value.id && $0.relativePath == value.relativePath
    }) {
      attachments[index] = value
    }
    if let index = poll?.choices.firstIndex(where: {
      $0.image?.id == value.id && $0.image?.relativePath == value.relativePath
    }) {
      poll?.choices[index].image = value
    }
  }

  public var updatedAt: Date
  public var revision: UUID?
  /// Linked items can only be saved or published through their thread's guarded transaction.
  public let threadID: UUID?
  /// A draft carries at most one server-pulled GIF; the reviewed upload form is one animation.
  public var remoteGif: DraftAttachment? { attachments.first { $0.isRemote } }
  /// The reviewed creation shape this draft needs, derived only from what is stored.
  public var creationIntent: DraftCreationIntent {
    if videoSource != nil { return .sourceVideo }
    if remoteGif != nil { return .remoteGif }
    if attachments.contains(where: { !$0.tags.isEmpty }) { return .taggedPhotos }
    return .plain
  }
  /// Tags, a remote GIF and a video source all need their reviewed shape; a combination is
  /// never sent.
  public var hasUnsupportedMediaIntents: Bool {
    let intents = [
      videoSource != nil, remoteGif != nil, attachments.contains(where: { !$0.tags.isEmpty }),
    ].filter { $0 }.count
    return intents > 1
  }
  public init(
    id: UUID = UUID(), owner: AccountID, target: DraftTarget, text: String,
    attachments: [DraftAttachment] = [], poll: DraftPoll? = nil,
    updatedAt: Date = Date(), revision: UUID? = nil, threadID: UUID? = nil,
    options: DraftPostOptions = .default, videoSource: DraftVideoSource? = nil,
    unsent: UnsentPublication? = nil
  ) {
    self.id = id
    self.owner = owner
    self.target = target
    self.text = text
    self.attachments = attachments
    self.poll = poll
    self.options = options
    self.videoSource = videoSource
    self.unsent = unsent
    self.updatedAt = updatedAt
    self.revision = revision
    self.threadID = threadID
  }
}

/// A stored draft row that does not decode or breaks a draft invariant. It is kept untouched;
/// no reader turns it into an empty or independent draft.
public struct UnreadableDraft: Sendable, Equatable, Identifiable {
  public let id: UUID
  public let owner: AccountID?
  public init(id: UUID, owner: AccountID?) {
    self.id = id
    self.owner = owner
  }
}

/// Authoritative receipt presence captured during one validated `DraftStore` snapshot read, so
/// list-level publish restoration skips per-item queries for drafts that carry no receipt.
package struct DraftBatchPublicationSnapshot: Sendable, Equatable {
  package let storeID: ObjectIdentifier
  package let owner: AccountRef
  package let receiptDraftIDs: Set<UUID>
  package let confirmedReplyIDs: Set<UUID>

  package init(
    storeID: ObjectIdentifier, owner: AccountRef, receiptDraftIDs: Set<UUID>,
    confirmedReplyIDs: Set<UUID> = []
  ) {
    self.storeID = storeID
    self.owner = owner
    self.receiptDraftIDs = receiptDraftIDs
    self.confirmedReplyIDs = confirmedReplyIDs
  }
}

public struct DraftBatch: Sendable, Equatable {
  public let drafts: [Draft]
  public let threads: [ThreadDraft]
  public let unreadable: [UnreadableDraft]
  package let publicationSnapshot: DraftBatchPublicationSnapshot?

  public init(drafts: [Draft], unreadable: [UnreadableDraft], threads: [ThreadDraft] = []) {
    self.drafts = drafts
    self.threads = threads
    self.unreadable = unreadable
    self.publicationSnapshot = nil
  }

  package init(
    drafts: [Draft], unreadable: [UnreadableDraft], threads: [ThreadDraft] = [],
    publicationSnapshot: DraftBatchPublicationSnapshot?
  ) {
    self.drafts = drafts
    self.threads = threads
    self.unreadable = unreadable
    self.publicationSnapshot = publicationSnapshot
  }

  public static func == (lhs: DraftBatch, rhs: DraftBatch) -> Bool {
    lhs.drafts == rhs.drafts && lhs.threads == rhs.threads && lhs.unreadable == rhs.unreadable
  }
}
