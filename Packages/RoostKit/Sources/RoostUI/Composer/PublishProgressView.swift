import RoostApplication
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostPlatform
import SwiftUI

struct PostingLimitNotice: View {
  var body: some View {
    StatusRow(
      tone: .unknown,
      Text("X is temporarily limiting posts. Your draft is saved. Wait for the limit to reset.")
    )
    .accessibilityIdentifier("composer-post-limited")
  }
}

/// A process-owned operation; only observation belongs to this view. Each state reads as a
/// status row with its symbol (work under way with a spinner), in the footnote size, so a
/// publication looks the same in the editor, in Drafts and for each part of a thread.
struct PublishProgressView: View {
  let snapshot: PublishTaskSnapshot
  /// When the draft was last saved, in a list of drafts: the status line ends with it, as a row's
  /// details end with their time.
  var date: Date? = nil
  let cancel: () -> Void
  @Environment(\.locale) private var locale
  @Environment(\.calendar) private var calendar
  @Environment(\.timeZone) private var timeZone

  init(snapshot: PublishTaskSnapshot, date: Date? = nil, cancel: @escaping () -> Void) {
    self.snapshot = snapshot
    self.date = date
    self.cancel = cancel
  }

  /// The status, then " · 5m" when the row has a time.
  private func dated(_ message: Text) -> Text {
    guard let date else { return message }
    let time = ReadingDate.text(date, locale: locale, calendar: calendar, timeZone: timeZone)
    return Text("\(message)\(DatedText.separator)\(time)")
  }
  private func status(_ tone: NoticeTone, _ message: Text) -> StatusRow {
    StatusRow(tone: tone, dated(message))
  }
  private func working(_ message: Text) -> StatusRow {
    StatusRow(working: dated(message))
  }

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
    VStack(alignment: .leading, spacing: ReadingStyle.componentSpacing) {
      if snapshot.stopping {
        working(Text("Stopping…"))
      } else {
        switch snapshot.phase {
        case .preparing: working(Text("Preparing post…"))
        case .uploading:
          AttachmentUploadProgressView(
            progress: snapshot.upload,
            index: min(snapshot.totalAttachments, snapshot.completedAttachments + 1),
            total: snapshot.totalAttachments)
        case .metadata: working(Text("Saving photo descriptions…"))
        case .publishing:
          working(Text("Waiting for X to confirm the post…"))
        case .verifying: working(Text(verificationTitle))
        case .needsVerification: status(.unknown, Text(verificationMessage))
        case .completed: status(.success, Text("Post confirmed"))
        case .confirmedEarlier:
          status(.success, Text("Earlier post confirmed; edited draft kept."))
        case .cancelled:
          dated(Text("Posting stopped. Your draft is kept.")).foregroundStyle(.secondary)
        case .interrupted:
          status(.failure, Text("Upload interrupted. Your draft is kept."))
        case .failed(.publishing) where !snapshot.refusalCodes.isEmpty:
          // X answered and refused: this is a refusal, not an uncertain attempt.
          if snapshot.failureCause == .rateLimited {
            PostingLimitNotice()
          } else {
            status(.failure, Text("X refused this post. Your draft is kept."))
          }
          if let codes = Self.codeSummary(snapshot.refusalCodes) {
            Text(codes).foregroundStyle(.secondary)
              .accessibilityIdentifier("composer-refusal-codes")
          }
        case .failed(let stage)
        where snapshot.refusalCodes.isEmpty && !snapshot.dispatched
          && stage != .publishing && stage != .verifying:
          // Nothing was handed to the transport, so the draft is simply unsent.
          status(.failure, Text("Posting failed before anything was sent. Your draft is kept."))
        case .failed(.publishing) where !snapshot.dispatched:
          status(.failure, Text("Posting failed before anything was sent. Your draft is kept."))
        case .failed(.publishing):
          // The request left the device, so it may have been accepted even without an answer.
          if snapshot.failureCause == .rateLimited { PostingLimitNotice() }
          status(.unknown, Text("This post may already be on X. Check your profile."))
        case .failed: status(.failure, Text("Posting failed. Your draft is kept."))
        }
      }
      if snapshot.canCancel {
        Button("Stop before posting", role: .destructive, action: cancel)
          .buttonStyle(.borderless).overhangingTarget()
          .accessibilityIdentifier("composer-stop-upload")
      }
    }
    .font(.footnote)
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
          StatusRow(working: Text("Processing attachment \(index) of \(total)…"))
        }
      case .finalizing:
        StatusRow(working: Text("Confirming attachment \(index) of \(total)…"))
      case .appending:
        ProgressView(
          value: progress.map { Double($0.transferredBytes) / Double(max(1, $0.totalBytes)) }
        ) {
          Text("Uploading attachment \(index) of \(total)…")
        }
      default:
        StatusRow(working: Text("Preparing attachment \(index) of \(total)…"))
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
    VStack(alignment: .leading, spacing: ReadingStyle.componentSpacing) {
      if snapshot.stopping {
        StatusRow(working: Text("Stopping…"))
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
        case .preparing(.publishing): StatusRow(working: Text("Waiting for X to confirm the post…"))
        case .preparing: StatusRow(working: Text("Publishing the next part…"))
        case .verifying: StatusRow(working: Text("Confirming the author and reply chain…"))
        case .stopped:
          StatusRow(
            tone: .unknown,
            Text("Thread stopped. Confirmed posts are kept; unsent parts remain drafts."))
        case .completed: StatusRow(tone: .success, Text("Thread posted."))
        case .failed(.publishing) where snapshot.failureCause == .rateLimited:
          PostingLimitNotice()
        case .failed:
          StatusRow(
            tone: .failure,
            Text(
              "The next part could not be prepared. Edit it and continue from the saved prefix."))
        case .needsVerification:
          StatusRow(
            tone: .unknown,
            Text("This post was acknowledged. A fresh detail check is required before continuing.")
          )
        case .uncertain:
          if snapshot.failureCause == .rateLimited { PostingLimitNotice() }
          StatusRow(
            tone: .unknown,
            Text(
              "The next part may already be on X. Later parts have not been sent. Confirm this part before continuing."
            ))
        }
      }
      if snapshot.phase.isRunning {
        Button("Stop after current part", action: stop).disabled(snapshot.stopping)
          .buttonStyle(.borderless).overhangingTarget()
          .accessibilityIdentifier(stopIdentifier)
      }
    }.font(.footnote).accessibilityElement(children: .contain)
      .accessibilityIdentifier("draft-thread-progress")
  }
}
