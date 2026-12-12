import Foundation
import RoostDomain
import RoostIdentity

/// Identifies one local attachment preview across account, file identity, media edit, size, and
/// type changes without reacting to unrelated metadata such as alt text or upload state.
nonisolated struct ComposerAttachmentThumbnailIdentity: Equatable, Sendable {
  let owner: AccountRef
  let attachmentID: UUID
  let relativePath: String
  let edit: DraftMediaEdit?
  let byteCount: Int?
  let contentType: String?
  let isRemote: Bool

  init(owner: AccountRef, attachment: DraftAttachment) {
    self.owner = owner
    attachmentID = attachment.id
    relativePath = attachment.relativePath
    edit = attachment.edit
    byteCount = attachment.byteCount
    contentType = attachment.contentType
    isRemote = attachment.isRemote
  }
}

/// Off-main-actor attachment store helpers shared by composer deletion cleanup and thumbnails.
nonisolated enum ComposerAttachmentIO {
  /// Removes already-unreferenced local attachment files off the main actor. Once a durable
  /// deletion has committed, cleanup runs to completion even if the calling task was cancelled.
  static func removeFiles(
    _ files: [DraftAttachment], owner: AccountID, from store: any AttachmentStoring
  ) async {
    guard files.contains(where: { !$0.isRemote }) else { return }
    await performRemoveFiles(files, owner: owner, from: store)
  }

  @concurrent private static func performRemoveFiles(
    _ files: [DraftAttachment], owner: AccountID, from store: any AttachmentStoring
  ) async {
    for file in files where !file.isRemote {
      try? store.remove(file, owner: owner)
    }
  }

  /// Resolves a local attachment URL off the main actor. Returns `nil` when cancelled, remote,
  /// or missing on disk.
  static func resolveURL(
    for attachment: DraftAttachment, owner: AccountID, in store: any AttachmentStoring
  ) async -> URL? {
    guard !Task.isCancelled, !attachment.isRemote else { return nil }
    return await performResolveURL(for: attachment, owner: owner, in: store)
  }

  @concurrent private static func performResolveURL(
    for attachment: DraftAttachment, owner: AccountID, in store: any AttachmentStoring
  ) async -> URL? {
    guard !Task.isCancelled else { return nil }
    let url = try? store.url(for: attachment, owner: owner)
    guard !Task.isCancelled else { return nil }
    return url
  }
}
