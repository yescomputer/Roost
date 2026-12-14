import Foundation
import RoostApplication
import RoostDomain
import RoostIdentity
import RoostMedia
import Testing

@testable import RoostUI

struct ComposerAttachmentStatusTests {
  private let owner = AccountRef(id: AccountID(userID: "author-1"), sessionGeneration: 1)
  private let otherSession = AccountRef(id: AccountID(userID: "author-1"), sessionGeneration: 2)
  private let otherAccount = AccountRef(id: AccountID(userID: "author-2"), sessionGeneration: 1)

  private func attachment(
    id: UUID = UUID(), altText: String? = nil, warnings: [MediaSensitiveWarning]? = nil,
    upload: UploadedMedia? = nil
  ) -> DraftAttachment {
    DraftAttachment(
      id: id, relativePath: "\(id.uuidString).png", contentType: "image/png", byteCount: 1024,
      upload: upload, altText: altText, warnings: warnings)
  }

  private func receipt(
    mediaID: String, altText: String? = nil, warnings: [MediaSensitiveWarning] = [],
    category: String = "tweet_image"
  ) -> UploadedMedia {
    UploadedMedia(
      mediaID: mediaID, byteCount: 1024, sha256: "sha-\(mediaID)", uploadedAt: Date(),
      altText: altText.map { .confirmed($0) }, category: category,
      warning: warnings.isEmpty ? nil : .confirmed(warnings))
  }

  /// How `attachment` of the draft `draftID`, which `owner` wrote, shows to `owner` (by default
  /// that same session) while composing a `tweet_image` upload.
  private func state(
    _ attachment: DraftAttachment, publication: PublishTaskSnapshot? = nil,
    owner viewer: AccountRef? = nil, draftID: UUID, canRetry: Bool = false,
    sendDelayActive: Bool = false
  ) -> ComposerAttachmentUploadState {
    ComposerAttachmentUploadState.resolve(
      attachment: attachment, draftID: draftID, draftOwner: owner.id, owner: viewer ?? owner,
      publication: publication, expectedCategory: "tweet_image", canRetry: canRetry,
      sendDelayActive: sendDelayActive)
  }

  @Test func localDraftEditingAndSendDelayNeverShowActiveOrFakeProgress() {
    let draftID = UUID()
    let a = attachment()
    let b = attachment(upload: receipt(mediaID: "prior-ok"))

    #expect(
      state(a, draftID: draftID, canRetry: true)
        == .idle)
    #expect(
      state(a, draftID: draftID, sendDelayActive: true)
        == .idle)
    // Prior valid receipt stays marked uploaded during send delay without faking upload progress.
    #expect(
      state(b, draftID: draftID, sendDelayActive: true)
        == .uploaded)
  }

  @Test func activeProgressAndProcessingMatchOnlyTheExactAttachmentWithoutFakingNumbers() {
    let draftID = UUID()
    let a = attachment(upload: receipt(mediaID: "media-a"))
    let b = attachment()
    let c = attachment()
    let draft = Draft(
      id: draftID, owner: owner.id, target: .newPost, text: "Multi", attachments: [a, b, c])

    let uploadingSnapshot = PublishTaskSnapshot(
      attempt: UUID(), publicationAttempt: nil, owner: owner, draft: draft, phase: .uploading,
      completedAttachments: 1, totalAttachments: 3,
      upload: UploadProgress(
        stage: .appending, transferredBytes: 300, confirmedBytes: 0, totalBytes: 1000),
      stopping: false, activeAttachmentID: b.id)
    #expect(
      state(a, publication: uploadingSnapshot, draftID: draftID) == .uploaded)
    #expect(
      state(b, publication: uploadingSnapshot, draftID: draftID) == .uploading(fraction: 0.3))
    #expect(
      state(c, publication: uploadingSnapshot, draftID: draftID) == .idle)

    // Processing without server percent stays indeterminate (nil), never fabricated.
    let processingNoPercent = PublishTaskSnapshot(
      attempt: UUID(), publicationAttempt: nil, owner: owner, draft: draft, phase: .uploading,
      completedAttachments: 1, totalAttachments: 3,
      upload: UploadProgress(
        stage: .processing, transferredBytes: 1000, confirmedBytes: 1000, totalBytes: 1000,
        processingPercent: nil),
      stopping: false, activeAttachmentID: b.id)
    #expect(
      state(b, publication: processingNoPercent, draftID: draftID) == .processing(percent: nil))

    // Processing with server-reported percent reflects exact percent.
    let processingWithPercent = PublishTaskSnapshot(
      attempt: UUID(), publicationAttempt: nil, owner: owner, draft: draft, phase: .uploading,
      completedAttachments: 1, totalAttachments: 3,
      upload: UploadProgress(
        stage: .processing, transferredBytes: 1000, confirmedBytes: 1000, totalBytes: 1000,
        processingPercent: 65),
      stopping: false, activeAttachmentID: b.id)
    #expect(
      state(b, publication: processingWithPercent, draftID: draftID) == .processing(percent: 65))
  }

  @Test func failureAttributionAccountDraftIsolationAndEditInvalidation() {
    let draftID = UUID()
    let otherDraftID = UUID()
    let a = attachment(altText: "Old alt", upload: receipt(mediaID: "m1", altText: "Old alt"))
    let b = attachment()
    let c = attachment()
    let draft = Draft(
      id: draftID, owner: owner.id, target: .newPost, text: "Multi", attachments: [a, b, c])

    let failedSnapshot = PublishTaskSnapshot(
      attempt: UUID(), publicationAttempt: nil, owner: owner, draft: draft,
      phase: .failed(.uploading), completedAttachments: 1, totalAttachments: 3,
      upload: nil, stopping: false, failedAttachmentID: b.id)

    // Matching owner + draft: A succeeded, B failed with retry, C stays idle.
    #expect(
      state(a, publication: failedSnapshot, draftID: draftID, canRetry: true) == .uploaded)
    #expect(
      state(b, publication: failedSnapshot, draftID: draftID, canRetry: true)
        == .failed(canRetry: true))
    #expect(
      state(c, publication: failedSnapshot, draftID: draftID, canRetry: true) == .idle)

    // Cross-draft, cross-session, and cross-account isolation: failedSnapshot never leaks.
    #expect(
      state(b, publication: failedSnapshot, draftID: otherDraftID, canRetry: true) == .idle)
    #expect(
      state(b, publication: failedSnapshot, owner: otherSession, draftID: draftID, canRetry: true)
        == .idle)
    #expect(
      state(a, publication: failedSnapshot, owner: otherAccount, draftID: draftID, canRetry: true)
        == .idle)

    // Editing A's ALT text invalidates its prior uploaded badge; editing B clears stale failure.
    var editedA = a
    editedA.altText = "Changed alt"
    #expect(
      state(editedA, publication: failedSnapshot, draftID: draftID, canRetry: true) == .idle)

    var editedB = b
    editedB.altText = "Added alt after fail"
    #expect(
      state(editedB, publication: failedSnapshot, draftID: draftID, canRetry: true) == .idle)
  }
}
