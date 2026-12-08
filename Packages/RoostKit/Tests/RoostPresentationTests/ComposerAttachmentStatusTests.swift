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

  @Test func localDraftEditingAndSendDelayNeverShowActiveOrFakeProgress() {
    let draftID = UUID()
    let a = attachment()
    let b = attachment(upload: receipt(mediaID: "prior-ok"))

    #expect(
      ComposerAttachmentUploadState.resolve(
        attachment: a, draftID: draftID, draftOwner: owner.id, owner: owner,
        publication: nil, expectedCategory: "tweet_image", canRetry: true, sendDelayActive: false)
        == .idle)
    #expect(
      ComposerAttachmentUploadState.resolve(
        attachment: a, draftID: draftID, draftOwner: owner.id, owner: owner,
        publication: nil, expectedCategory: "tweet_image", canRetry: false, sendDelayActive: true)
        == .idle)
    // Prior valid receipt stays marked uploaded during send delay without faking upload progress.
    #expect(
      ComposerAttachmentUploadState.resolve(
        attachment: b, draftID: draftID, draftOwner: owner.id, owner: owner,
        publication: nil, expectedCategory: "tweet_image", canRetry: false, sendDelayActive: true)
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
      ComposerAttachmentUploadState.resolve(
        attachment: a, draftID: draftID, draftOwner: owner.id, owner: owner,
        publication: uploadingSnapshot, expectedCategory: "tweet_image", canRetry: false,
        sendDelayActive: false) == .uploaded)
    #expect(
      ComposerAttachmentUploadState.resolve(
        attachment: b, draftID: draftID, draftOwner: owner.id, owner: owner,
        publication: uploadingSnapshot, expectedCategory: "tweet_image", canRetry: false,
        sendDelayActive: false) == .uploading(fraction: 0.3))
    #expect(
      ComposerAttachmentUploadState.resolve(
        attachment: c, draftID: draftID, draftOwner: owner.id, owner: owner,
        publication: uploadingSnapshot, expectedCategory: "tweet_image", canRetry: false,
        sendDelayActive: false) == .idle)

    // Processing without server percent stays indeterminate (nil), never fabricated.
    let processingNoPercent = PublishTaskSnapshot(
      attempt: UUID(), publicationAttempt: nil, owner: owner, draft: draft, phase: .uploading,
      completedAttachments: 1, totalAttachments: 3,
      upload: UploadProgress(
        stage: .processing, transferredBytes: 1000, confirmedBytes: 1000, totalBytes: 1000,
        processingPercent: nil),
      stopping: false, activeAttachmentID: b.id)
    #expect(
      ComposerAttachmentUploadState.resolve(
        attachment: b, draftID: draftID, draftOwner: owner.id, owner: owner,
        publication: processingNoPercent, expectedCategory: "tweet_image", canRetry: false,
        sendDelayActive: false) == .processing(percent: nil))

    // Processing with server-reported percent reflects exact percent.
    let processingWithPercent = PublishTaskSnapshot(
      attempt: UUID(), publicationAttempt: nil, owner: owner, draft: draft, phase: .uploading,
      completedAttachments: 1, totalAttachments: 3,
      upload: UploadProgress(
        stage: .processing, transferredBytes: 1000, confirmedBytes: 1000, totalBytes: 1000,
        processingPercent: 65),
      stopping: false, activeAttachmentID: b.id)
    #expect(
      ComposerAttachmentUploadState.resolve(
        attachment: b, draftID: draftID, draftOwner: owner.id, owner: owner,
        publication: processingWithPercent, expectedCategory: "tweet_image", canRetry: false,
        sendDelayActive: false) == .processing(percent: 65))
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
      ComposerAttachmentUploadState.resolve(
        attachment: a, draftID: draftID, draftOwner: owner.id, owner: owner,
        publication: failedSnapshot, expectedCategory: "tweet_image", canRetry: true,
        sendDelayActive: false) == .uploaded)
    #expect(
      ComposerAttachmentUploadState.resolve(
        attachment: b, draftID: draftID, draftOwner: owner.id, owner: owner,
        publication: failedSnapshot, expectedCategory: "tweet_image", canRetry: true,
        sendDelayActive: false) == .failed(canRetry: true))
    #expect(
      ComposerAttachmentUploadState.resolve(
        attachment: c, draftID: draftID, draftOwner: owner.id, owner: owner,
        publication: failedSnapshot, expectedCategory: "tweet_image", canRetry: true,
        sendDelayActive: false) == .idle)

    // Cross-draft, cross-session, and cross-account isolation: failedSnapshot never leaks.
    #expect(
      ComposerAttachmentUploadState.resolve(
        attachment: b, draftID: otherDraftID, draftOwner: owner.id, owner: owner,
        publication: failedSnapshot, expectedCategory: "tweet_image", canRetry: true,
        sendDelayActive: false) == .idle)
    #expect(
      ComposerAttachmentUploadState.resolve(
        attachment: b, draftID: draftID, draftOwner: owner.id, owner: otherSession,
        publication: failedSnapshot, expectedCategory: "tweet_image", canRetry: true,
        sendDelayActive: false) == .idle)
    #expect(
      ComposerAttachmentUploadState.resolve(
        attachment: a, draftID: draftID, draftOwner: owner.id, owner: otherAccount,
        publication: failedSnapshot, expectedCategory: "tweet_image", canRetry: true,
        sendDelayActive: false) == .idle)

    // Editing A's ALT text invalidates its prior uploaded badge; editing B clears stale failure.
    var editedA = a
    editedA.altText = "Changed alt"
    #expect(
      ComposerAttachmentUploadState.resolve(
        attachment: editedA, draftID: draftID, draftOwner: owner.id, owner: owner,
        publication: failedSnapshot, expectedCategory: "tweet_image", canRetry: true,
        sendDelayActive: false) == .idle)

    var editedB = b
    editedB.altText = "Added alt after fail"
    #expect(
      ComposerAttachmentUploadState.resolve(
        attachment: editedB, draftID: draftID, draftOwner: owner.id, owner: owner,
        publication: failedSnapshot, expectedCategory: "tweet_image", canRetry: true,
        sendDelayActive: false) == .idle)
  }
}
