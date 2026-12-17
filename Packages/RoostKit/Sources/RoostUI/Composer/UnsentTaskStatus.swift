#if canImport(UIKit)
  import Foundation
  import Observation
  import RoostDomain
  import RoostIdentity
  import RoostApplication
  import SwiftUI
  import UIKit

  struct UnsentTaskStatus: View {
    let model: UnsentPostsModel
    let snapshot: UnsentTaskSnapshot
    @State private var acknowledging = false
    var body: some View {
      VStack(alignment: .leading, spacing: 8) {
        if let receipt = snapshot.receipt, receipt.operation.isDelete,
          snapshot.outcome != .confirmed
        {
          ForEach(receipt.targets) { target in
            VStack(alignment: .leading) {
              Text(target.content.text ?? target.id).lineLimit(2)
              Text(
                receipt.confirmedDeleted.contains(target.id)
                  ? "Confirmed absent" : "Still needs checking")
            }.accessibilityIdentifier("unsent-delete-progress-" + target.id)
          }
        }
        switch snapshot.outcome {
        case .confirmed: StatusRow(tone: .success, Text("Confirmed"))
        case .unlocked: Text("Unlocked. You can edit this copy. Nothing was sent again.")
        case .localCleanupPending:
          StatusRow(tone: .unknown, Text("X has confirmed the action. Local cleanup is pending."))
          Button("Retry local cleanup") { Task { await model.reconcile(snapshot) } }
            .accessibilityIdentifier(
              "unsent-retry-local-cleanup")
        case .notSent:
          StatusRow(tone: .failure, Text("Not sent. Your content is still on this device."))
            .accessibilityIdentifier("unsent-operation-error")
        case .refused(let codes):
          StatusRow(
            tone: .failure,
            Text(
              "X refused the request. Error codes: \(codes.map(String.init).joined(separator: ", "))"
            )
          )
          .accessibilityIdentifier("unsent-operation-error")
        case .publishedDraftRemains:
          StatusRow(tone: .unknown, Text("Posted. The X draft remains or needs checking."))
          if let cleanup = snapshot.cleanupOutcome {
            if case .refused(let codes) = cleanup {
              Text(
                "X refused the request. Error codes: \(codes.map(String.init).joined(separator: ", "))"
              )
            } else if case .notSent = cleanup {
              Text("Draft cleanup has not been sent.")
            } else {
              Text("Draft cleanup outcome is unknown.")
            }
          }
          Button("Retry X draft cleanup") { Task { await model.retryCleanup(snapshot) } }
            .accessibilityIdentifier("unsent-retry-source-cleanup")
        case .unknown, .noMatch, .candidates, .scheduledMayHavePublished:
          StatusRow(
            tone: .unknown, Text("The outcome is unknown. Check first to avoid duplicates.")
          )
          .accessibilityIdentifier("unsent-outcome")
          if snapshot.outcome == .scheduledMayHavePublished {
            Text("It may already have been posted. Check your profile.")
          }
          Button("Read again to check") { Task { await model.reconcile(snapshot) } }
            .accessibilityIdentifier(
              "unsent-reconcile")
          if case .candidates(let candidates) = snapshot.outcome {
            Text("Several objects match. Choose the one to keep.")
            ForEach(candidates) { candidate in
              Button {
                Task { await model.reconcile(snapshot, choosing: candidate.id) }
              } label: {
                VStack(alignment: .leading, spacing: 5) {
                  UnsentRow(post: candidate).font(.body)
                  if candidates.contains(where: {
                    $0.id != candidate.id && $0.content == candidate.content
                      && $0.executeAt == candidate.executeAt && $0.state == candidate.state
                  }) {
                    Text(candidate.id).font(.caption.monospaced()).foregroundStyle(.secondary)
                  }
                }
                .frame(maxWidth: .infinity, minHeight: ReadingStyle.minimumTap, alignment: .leading)
                .contentShape(Rectangle())
              }.accessibilityIdentifier("unsent-candidate-" + candidate.id)
            }
          }
          if snapshot.outcome == .noMatch || snapshot.outcome == .scheduledMayHavePublished {
            Button(
              snapshot.outcome == .scheduledMayHavePublished
                ? "I checked my profile. Finish this local action"
                : "I checked. Nothing was created"
            ) { acknowledging = true }
            .accessibilityIdentifier(
              "unsent-acknowledge-none")
          }
        }
      }
      .font(.footnote).disabled(model.busy)
      .alert(
        snapshot.outcome == .scheduledMayHavePublished
          ? "Finish this local action after checking your profile?"
          : "Confirm that nothing was created?",
        isPresented: $acknowledging
      ) {
        Button("Confirm and unlock") { Task { await model.acknowledge(snapshot) } }
          .accessibilityIdentifier(
            "unsent-unlock-confirm")
        Button("Cancel", role: .cancel) {}
      } message: {
        Text(
          "X may show the object later, or a scheduled post may already have been sent. Sending again after unlocking may create a duplicate."
        )
      }
    }
  }
#endif
