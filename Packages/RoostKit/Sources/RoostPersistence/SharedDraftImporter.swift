public import Foundation
public import RoostDomain
public import RoostIdentity
public import RoostShare
import UniformTypeIdentifiers

/// Turns what the share extension left in the inbox into new-post drafts of the account active
/// when they are imported. A share keeps its ID as the draft's, so importing it again after an
/// interrupted run finds the draft already there and only clears the inbox.
public struct SharedDraftImporter: Sendable {
  private let inbox: ShareInbox
  private let drafts: DraftStore
  private let attachments: any AttachmentStoring
  private let selectedItems: Set<UUID>?
  public init(
    inbox: ShareInbox, drafts: DraftStore, attachments: any AttachmentStoring,
    selectedItems: Set<UUID>? = nil
  ) {
    self.inbox = inbox
    self.drafts = drafts
    self.attachments = attachments
    self.selectedItems = selectedItems
  }

  @concurrent public func importPending(
    into owner: AccountRef, includeMessages: Bool = true
  ) async -> ShareImportReport {
    let batch = inbox.pending(only: selectedItems)
    var report = ShareImportReport(kept: batch.unsupported.count, discarded: batch.discarded)
    for item in batch.items {
      guard !Task.isCancelled else {
        report.kept += 1
        continue
      }
      var copied: [DraftAttachment] = []
      do {
        try await drafts.validateOwner(owner)
        if case .message(let conversationID) = item.destination {
          guard includeMessages else { continue }
          let messageText = item.draftText.trimmingCharacters(in: .whitespacesAndNewlines)
          if !messageText.isEmpty {
            report.messages.append(
              PendingSharedMessage(
                id: item.id, conversationID: conversationID, text: item.draftText))
          } else {
            report.discarded += 1
            try? inbox.remove(item.id)
          }
          continue
        }
        for attachment in item.attachments {
          copied.append(
            try attachments.importFile(
              from: try inbox.fileURL(for: attachment, of: item), owner: owner,
              contentType: UTType(attachment.typeIdentifier)?.preferredMIMEType))
        }
        _ = try await drafts.save(
          Draft(
            id: item.id, owner: owner.id, target: .newPost, text: item.draftText,
            attachments: copied, updatedAt: item.createdAt), owner: owner)
        report.imported.append(item.id)
        try? inbox.remove(item.id)
      } catch DraftError.changed, DraftError.wrongOwner {
        // The share is a draft already, imported by an earlier run or a newer build.
        rollBack(copied, owner: owner.id)
        try? inbox.remove(item.id)
      } catch {
        rollBack(copied, owner: owner.id)
        report.kept += 1
      }
    }
    return report
  }

  /// Removes a shared direct-message item after the conversation UI has consumed or dismissed it.
  public func acknowledgeSharedMessage(_ id: UUID) {
    try? inbox.remove(id)
  }

  private func rollBack(_ copied: [DraftAttachment], owner: AccountID) {
    for attachment in copied { try? attachments.remove(attachment, owner: owner) }
  }
}
