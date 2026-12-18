public import Foundation
public import RoostApplication
public import RoostDomain
public import RoostIdentity
import RoostMedia
import RoostText
import SwiftUI

/// Per-attachment upload status shown on each attachment's own thumbnail in the composer.
/// Derived strictly from actual coordinator/draft state for the matching account, draft, and
/// attachment identity; never fabricates progress or starts uploads during local draft editing.
public nonisolated enum ComposerAttachmentUploadState: Sendable, Equatable {
  case idle
  case preparing
  case uploading(fraction: Double?)
  case processing(percent: Int?)
  case savingMetadata
  case uploaded
  case failed(canRetry: Bool)

  /// Checks whether an attachment's persisted upload receipt is still valid for the current
  /// local attachment metadata (ALT text, content warnings, remote GIF origin, and upload category).
  public static func hasValidReceipt(
    for attachment: DraftAttachment, expectedCategory: String?
  ) -> Bool {
    guard let upload = attachment.upload else { return false }
    if let category = upload.category, let expectedCategory, category != expectedCategory {
      return false
    }
    if attachment.isRemote {
      return upload.gifOrigin?.assetID == attachment.remoteGif?.assetID
    }
    let description = PhotoAltText.normalized(attachment.altText)
    return upload.altText?.text == description
      && (upload.warning?.warnings ?? []) == attachment.sensitiveWarnings
  }

  public static func resolve(
    attachment: DraftAttachment,
    draftID: UUID,
    draftOwner: AccountID,
    owner: AccountRef,
    publication: PublishTaskSnapshot?,
    expectedCategory: String?,
    canRetry: Bool,
    sendDelayActive: Bool
  ) -> Self {
    guard draftOwner == owner.id else { return .idle }
    let validReceipt = hasValidReceipt(for: attachment, expectedCategory: expectedCategory)
    let scopedPublication: PublishTaskSnapshot? =
      if let publication, publication.owner == owner, publication.id == draftID {
        publication
      } else {
        nil
      }

    // During send delay, publishing has not started yet; keep any prior valid receipt visible
    // without pretending an active upload is running.
    if sendDelayActive {
      return validReceipt ? .uploaded : .idle
    }

    guard let scopedPublication else {
      return validReceipt ? .uploaded : .idle
    }

    if scopedPublication.phase.isRunning {
      guard scopedPublication.activeAttachmentID == attachment.id else {
        return validReceipt ? .uploaded : .idle
      }
      switch scopedPublication.phase {
      case .metadata:
        return .savingMetadata
      case .preparing:
        return validReceipt ? .uploaded : .preparing
      case .uploading:
        if validReceipt, scopedPublication.upload == nil {
          return .uploaded
        }
        guard let progress = scopedPublication.upload else {
          return .preparing
        }
        switch progress.stage {
        case .preparing, .initializing:
          return .preparing
        case .appending:
          let fraction: Double? =
            progress.totalBytes > 0
            ? min(1, max(0, Double(progress.transferredBytes) / Double(progress.totalBytes)))
            : nil
          return .uploading(fraction: fraction)
        case .finalizing:
          return .processing(percent: nil)
        case .processing:
          return .processing(percent: progress.processingPercent)
        }
      default:
        return validReceipt ? .uploaded : .idle
      }
    }

    // Non-running terminal/paused publication states: attribute failure only to the exact
    // attachment that failed, and only while that attachment has not been edited since.
    if scopedPublication.failedAttachmentID == attachment.id,
      isAttachmentFailurePhase(scopedPublication.phase),
      matchesSnapshotAttachment(attachment, in: scopedPublication.draft)
    {
      return .failed(canRetry: canRetry)
    }

    return validReceipt ? .uploaded : .idle
  }

  private static func isAttachmentFailurePhase(_ phase: PublishTaskPhase) -> Bool {
    switch phase {
    case .failed(.preparing), .failed(.uploading), .failed(.metadata), .interrupted:
      true
    default:
      false
    }
  }

  private static func matchesSnapshotAttachment(_ current: DraftAttachment, in draft: Draft) -> Bool
  {
    guard let saved = draft.allAttachments.first(where: { $0.id == current.id }) else {
      return false
    }
    return saved.relativePath == current.relativePath
      && saved.edit == current.edit
      && saved.sensitiveWarnings == current.sensitiveWarnings
      && PhotoAltText.normalized(saved.altText) == PhotoAltText.normalized(current.altText)
      && saved.remoteGif == current.remoteGif
  }
}

#if canImport(UIKit)
  /// An attachment's upload state as one passive badge in its thumbnail's top leading corner,
  /// in the media badge's look: a spinner while it prepares, its percentage while it uploads or
  /// X processes it, a check once uploaded and a red mark when it failed. The thumbnail keeps
  /// its picture; the full wording is spoken and shows in the attachment's details.
  struct ComposerAttachmentThumbnailStatusOverlay: View {
    let state: ComposerAttachmentUploadState
    let attachmentID: UUID
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
      Group {
        switch state {
        case .idle:
          EmptyView()
        case .preparing, .savingMetadata, .uploading(fraction: nil), .processing(percent: nil):
          ProgressView().controlSize(.mini).tint(.white)
            .padding(MediaBadgeMetrics.symbolPadding).mediaBadge(in: Circle())
        case .uploading(let fraction?):
          percentage(Int((fraction * 100).rounded()))
        case .processing(let percent?):
          percentage(percent)
        case .uploaded:
          Image(systemName: "checkmark")
            .font(.caption.weight(.semibold))
            .padding(MediaBadgeMetrics.symbolPadding)
            .mediaBadge(in: Circle())
            // SwiftUI exempts `AnyTransition.opacity` from isolation checking; it is immutable.
            .transition(unsafe reduceMotion ? .opacity : .scale.combined(with: .opacity))
        case .failed:
          Image(systemName: "exclamationmark")
            .font(.caption.weight(.bold))
            .padding(MediaBadgeMetrics.symbolPadding)
            .foregroundStyle(.white)
            .background(.red, in: Circle())
        }
      }
      // One badge turning into the next fades; the percentage counts up in place.
      .animation(ReadingStyle.fade, value: state)
      .padding(MediaBadgeMetrics.inset)
      .accessibilityElement()
      .accessibilityHidden(state == .idle)
      .accessibilityLabel(accessibilityLabel)
      .accessibilityIdentifier("composer-attachment-status-" + attachmentID.uuidString)
    }

    private var accessibilityLabel: String {
      Self.statusText(for: state) ?? ""
    }

    private func percentage(_ value: Int) -> some View {
      Text(verbatim: "\(value)%").mediaBadgeLabel().rollingCount(value)
    }

    static func statusText(for state: ComposerAttachmentUploadState) -> String? {
      switch state {
      case .idle:
        return nil
      case .preparing:
        return String(localized: "Preparing upload…")
      case .uploading(let fraction):
        if let fraction {
          let percent = "\(Int((fraction * 100).rounded()))%"
          return String(localized: "Uploading \(percent)")
        }
        return String(localized: "Uploading…")
      case .processing(let percent):
        if let percent {
          let formatted = "\(percent)%"
          return String(localized: "Processing \(formatted)")
        }
        return String(localized: "Processing…")
      case .savingMetadata:
        return String(localized: "Saving description…")
      case .uploaded:
        return String(localized: "Uploaded")
      case .failed:
        return String(localized: "Upload failed")
      }
    }
  }
#endif
