public import Foundation
public import RoostDomain
public import RoostIdentity
public import RoostMedia
import RoostPlatform

/// In-process state only. A failed create remains uncertain until the person checks X.
public nonisolated enum PublishTaskPhase: Sendable, Equatable {
  case preparing, uploading, metadata, publishing, verifying
  case needsVerification(PostIdentity)
  case completed(PostIdentity)
  /// The known post belongs to an earlier saved revision, not this edited intent.
  case confirmedEarlier(PostIdentity)
  case failed(PublishStage)
  case cancelled
  case interrupted(MediaTaskInterruption)

  public var isRunning: Bool {
    switch self {
    case .preparing, .uploading, .metadata, .publishing, .verifying: true
    default: false
    }
  }
  public var canCancel: Bool {
    switch self {
    case .preparing, .uploading, .metadata: true
    default: false
    }
  }
}

public nonisolated struct PublishTaskSnapshot: Sendable, Equatable, Identifiable {
  public var id: UUID { draft.id }
  public let attempt: UUID
  public let publicationAttempt: UUID?
  public let owner: AccountRef
  public let draft: Draft
  public let phase: PublishTaskPhase
  public let failureCause: FailureCategory?
  /// X's complete refusal codes for this attempt; empty when nothing was refused.
  public let refusalCodes: [Int]
  /// Whether the request provably reached the transport. A dispatched attempt that has no
  /// answer is unknown, whatever its failure category says.
  public let dispatched: Bool
  public let completedAttachments: Int
  public let totalAttachments: Int
  public let upload: UploadProgress?
  /// The specific attachment currently being prepared, uploaded, or having metadata saved.
  public let activeAttachmentID: UUID?
  /// The specific attachment that failed or was interrupted during this attempt, if any.
  public let failedAttachmentID: UUID?
  public let stopping: Bool
  public let requiresMediaConfirmation: Bool
  public let requiresCommunityConfirmation: Bool
  public var requiresIntentConfirmation: Bool {
    requiresMediaConfirmation || requiresCommunityConfirmation
  }

  public init(
    attempt: UUID, publicationAttempt: UUID?, owner: AccountRef, draft: Draft,
    phase: PublishTaskPhase, completedAttachments: Int, totalAttachments: Int,
    upload: UploadProgress?, stopping: Bool, requiresMediaConfirmation: Bool = false,
    requiresCommunityConfirmation: Bool = false, failureCause: FailureCategory? = nil,
    refusalCodes: [Int] = [], dispatched: Bool = false,
    activeAttachmentID: UUID? = nil, failedAttachmentID: UUID? = nil
  ) {
    self.attempt = attempt
    self.publicationAttempt = publicationAttempt
    self.owner = owner
    self.draft = draft
    self.phase = phase
    self.failureCause = failureCause
    self.refusalCodes = refusalCodes
    self.dispatched = dispatched
    self.completedAttachments = completedAttachments
    self.totalAttachments = totalAttachments
    self.upload = upload
    self.activeAttachmentID = activeAttachmentID
    self.failedAttachmentID = failedAttachmentID
    self.stopping = stopping
    self.requiresMediaConfirmation = requiresMediaConfirmation
    self.requiresCommunityConfirmation = requiresCommunityConfirmation
  }

  /// Each attachment contributes equally. Byte counts apply only to the current upload,
  /// because HEIC preparation can change its length and later files are not prepared yet.
  public var attachmentFraction: Double? {
    guard totalAttachments > 0 else { return nil }
    let part = upload.map { Double($0.transferredBytes) / Double(max(1, $0.totalBytes)) } ?? 0
    return min(1, max(0, (Double(completedAttachments) + part) / Double(totalAttachments)))
  }
  public var canCancel: Bool { phase.canCancel && !stopping }
}

public nonisolated struct PublishProgress: Sendable {
  public let stage: PublishStage
  public let draft: Draft
  public let upload: UploadProgress?
  public let publicationAttempt: UUID?
  public let attachmentID: UUID?
  public init(
    stage: PublishStage, draft: Draft, upload: UploadProgress? = nil,
    publicationAttempt: UUID? = nil, attachmentID: UUID? = nil
  ) {
    self.stage = stage
    self.draft = draft
    self.upload = upload
    self.publicationAttempt = publicationAttempt
    self.attachmentID = attachmentID
  }
}

public nonisolated struct PublishInterruption: Error, Sendable {
  public let draft: Draft
  public let reason: MediaTaskInterruption
  public let attachmentID: UUID?
  public init(draft: Draft, reason: MediaTaskInterruption, attachmentID: UUID? = nil) {
    self.draft = draft
    self.reason = reason
    self.attachmentID = attachmentID
  }
}
