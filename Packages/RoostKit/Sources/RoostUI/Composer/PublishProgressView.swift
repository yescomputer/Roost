import RoostApplication
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostPlatform
import SwiftUI

struct PostingLimitNotice: View {
  var body: some View {
    Text("X is temporarily limiting posts. Your draft is saved. Wait for the limit to reset.")
      .accessibilityIdentifier("composer-post-limited")
  }
}

/// A process-owned operation; only observation belongs to this view.
struct PublishProgressView: View {
  let snapshot: PublishTaskSnapshot
  let cancel: () -> Void

  static func codeSummary(_ codes: [Int]) -> String? {
    let text = codes.map(String.init).joined(separator: ", ")
    return codes.isEmpty ? nil : String(localized: "Refusal codes: \(text)")
  }

  private var verificationTitle: LocalizedStringKey {
    snapshot.requiresCommunityConfirmation ? "Checking community post…" : "Checking posted media…"
  }
  private var verificationMessage: LocalizedStringKey {
    snapshot.requiresCommunityConfirmation
      ? "The community post still needs a fresh check. Your draft is kept."
      : "Posted media still need a fresh check. Your draft is kept."
  }
  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      if snapshot.stopping {
        ProgressView("Stopping…")
      } else {
        switch snapshot.phase {
        case .preparing: ProgressView("Preparing post…")
        case .uploading:
          AttachmentUploadProgressView(
            progress: snapshot.upload,
            index: min(snapshot.totalAttachments, snapshot.completedAttachments + 1),
            total: snapshot.totalAttachments)
        case .metadata: ProgressView("Saving photo descriptions…")
        case .publishing:
          ProgressView("Waiting for X to confirm the post…")
        case .verifying: ProgressView(verificationTitle)
        case .needsVerification: Text(verificationMessage)
        case .completed: Label("Post confirmed", systemImage: "checkmark.circle")
        case .confirmedEarlier: Text("Earlier post confirmed; edited draft kept.")
        case .cancelled: Text("Posting stopped. Your draft is kept.")
        case .interrupted: Text("Upload interrupted. Your draft is kept.")
        case .failed(.publishing) where !snapshot.refusalCodes.isEmpty:
          // X answered and refused: this is a refusal, not an uncertain attempt.
          if snapshot.failureCause == .rateLimited {
            PostingLimitNotice()
          } else {
            Text("X refused this post. Your draft is kept.")
          }
          if let codes = Self.codeSummary(snapshot.refusalCodes) {
            Text(codes).font(.caption).foregroundStyle(.secondary)
              .accessibilityIdentifier("composer-refusal-codes")
          }
        case .failed(let stage)
        where snapshot.refusalCodes.isEmpty && !snapshot.dispatched
          && stage != .publishing && stage != .verifying:
          // Nothing was handed to the transport, so the draft is simply unsent.
          Text("Posting failed before anything was sent. Your draft is kept.")
        case .failed(.publishing) where !snapshot.dispatched:
          Text("Posting failed before anything was sent. Your draft is kept.")
        case .failed(.publishing):
          // The request left the device, so it may have been accepted even without an answer.
          if snapshot.failureCause == .rateLimited { PostingLimitNotice() }
          Text("This post may already be on X. Check your profile.")
        case .failed: Text("Posting failed. Your draft is kept.")
        }
      }
      if snapshot.canCancel {
        Button("Stop before posting", role: .destructive, action: cancel)
          .accessibilityIdentifier("composer-stop-upload")
      }
    }
    .accessibilityIdentifier("publication-progress")
  }
}

/// The same stage presentation is used for ordinary posts and each part of a thread.
struct AttachmentUploadProgressView: View {
  let progress: UploadProgress?
  let index: Int
  let total: Int
  var body: some View {
    Group {
      switch progress?.stage {
      case .processing:
        if let percent = progress?.processingPercent {
          ProgressView(value: Double(percent), total: 100) {
            Text("Processing attachment \(index) of \(total)…")
          }
        } else {
          ProgressView("Processing attachment \(index) of \(total)…")
        }
      case .finalizing:
        ProgressView("Confirming attachment \(index) of \(total)…")
      case .appending:
        ProgressView(
          value: progress.map { Double($0.transferredBytes) / Double(max(1, $0.totalBytes)) }
        ) {
          Text("Uploading attachment \(index) of \(total)…")
        }
      default:
        ProgressView("Preparing attachment \(index) of \(total)…")
      }
    }.accessibilityIdentifier("attachment-upload-progress")
  }
}

/// Uses the same persisted prefix and coordinator phase as the thread editor; it never
/// starts or retries work when the drafts list opens.
struct ThreadPublicationSummary: View {
  let snapshot: ThreadPublishSnapshot
  var stopIdentifier = "draft-thread-stop"
  let stop: () -> Void
  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      if snapshot.stopping {
        ProgressView("Stopping…")
      } else {
        switch snapshot.phase {
        case .idle: EmptyView()
        case .preparing(.uploading):
          AttachmentUploadProgressView(
            progress: snapshot.upload,
            index: min(
              snapshot.group.nextItem?.allAttachments.count ?? 0,
              (snapshot.group.nextItem?.allAttachments.filter { $0.upload != nil }.count ?? 0) + 1),
            total: snapshot.group.nextItem?.allAttachments.count ?? 0)
        case .preparing(.publishing): ProgressView("Waiting for X to confirm the post…")
        case .preparing: ProgressView("Publishing the next part…")
        case .verifying:
          HStack(spacing: 8) {
            ProgressView()
            Text("Confirming the author and reply chain…")
          }
        case .stopped:
          Text("Thread stopped. Confirmed posts are kept; unsent parts remain drafts.")
        case .completed: Text("Thread posted.")
        case .failed(.publishing) where snapshot.failureCause == .rateLimited:
          PostingLimitNotice()
        case .failed:
          Text("The next part could not be prepared. Edit it and continue from the saved prefix.")
        case .needsVerification:
          Text("This post was acknowledged. A fresh detail check is required before continuing.")
        case .uncertain:
          if snapshot.failureCause == .rateLimited { PostingLimitNotice() }
          Text(
            "The next part may already be on X. Later parts have not been sent. Confirm this part before continuing."
          )
        }
      }
      if snapshot.phase.isRunning {
        Button("Stop after current part", action: stop).disabled(snapshot.stopping)
          .accessibilityIdentifier(stopIdentifier)
      }
    }.font(.footnote).accessibilityElement(children: .contain)
      .accessibilityIdentifier("draft-thread-progress")
  }
}
