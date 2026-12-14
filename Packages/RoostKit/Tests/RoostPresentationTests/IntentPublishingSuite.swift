import Foundation
import RoostApplication
import RoostDomain
import RoostIdentity
import RoostPersistence
import Testing

/// The fixture of the intent publishing suites: an on-disk draft store signed in as `owner`,
/// picked photos, an offline coordinator, and drafts whose one uploaded photo tags a user.
@MainActor protocol IntentPublishingSuite {
  var owner: AccountRef { get }
  /// Each picked photo holds `count` copies of `byte`.
  var photoFill: (byte: UInt8, count: Int) { get }
}

extension IntentPublishingSuite {
  func setup() async throws -> (DraftStore, AttachmentStore, URL) {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let database = try await PersistenceActor.open(
      url: root.appendingPathComponent("drafts.store"))
    try await installOfflineLogin(owner, in: database)
    return (DraftStore(persistence: database), AttachmentStore(root: root), root)
  }

  func coordinator(
    _ drafts: DraftStore, _ attachments: AttachmentStore, _ root: URL,
    _ intents: any PostCreating
  ) throws -> PublishCoordinator {
    try offlinePublishCoordinator(
      drafts: drafts, attachments: attachments, scratch: root, publisher: intents)
  }

  func photo(_ attachments: AttachmentStore, _ root: URL) throws -> DraftAttachment {
    let url = root.appendingPathComponent("picked-\(UUID().uuidString).png")
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(repeating: photoFill.byte, count: photoFill.count).write(to: url)
    return try attachments.importFile(from: url, owner: owner.id, contentType: "image/png")
  }

  /// An unsaved new post whose one photo is already uploaded and tags one user.
  func taggedDraft(
    _ drafts: DraftStore, _ attachments: AttachmentStore, _ root: URL, text: String = "tagged"
  ) async throws -> Draft {
    var draft = Draft(owner: owner.id, target: .newPost, text: text)
    draft.attachments = [try photo(attachments, root)]
    draft.attachments[0].upload = UploadedMedia(
      mediaID: "media-1", byteCount: 1, sha256: "s", uploadedAt: Date())
    draft.attachments[0].taggedUsers = [
      try #require(
        MediaTaggedUser(user: UserIdentity(userID: "17"), name: "Tag", username: "tag"))
    ]
    return draft
  }

  /// `taggedDraft`, saved.
  func tagged(_ drafts: DraftStore, _ attachments: AttachmentStore, _ root: URL)
    async throws -> Draft
  {
    try await drafts.save(try await taggedDraft(drafts, attachments, root), owner: owner)
  }
}
