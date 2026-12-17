import RoostDomain
import RoostIdentity
import SwiftUI

struct HiddenReplyView: View {
  let target: HiddenReplyTarget
  let model: HiddenReplyModel
  @Environment(\.dismiss) private var dismiss
  @State private var confirmed = false
  var body: some View {
    NavigationStack {
      ReadingForm {
        Section {
          if model.pending.contains(target) {
            StatusRow(working: Text("Checking hidden reply status…"))
          }
          if let value = model.values[target] {
            switch value.state {
            case .hidden:
              Text("This reply appears in the hidden replies directory.")
              change(false)
            case .visible:
              Text("The hidden replies directory is empty.")
              change(true)
            case .unknown:
              StatusRow(
                tone: .unknown,
                Text("This reply's hidden status could not be confirmed from the first page."))
              change(true)
              change(false)
            }
          }
          if model.failed.contains(target) {
            StatusRow(
              tone: .unknown,
              Text("Couldn't confirm the change. Check again before trying another change."))
          }
          Button("Check hidden reply status") {
            confirmed = false
            Task { await model.refresh(target) }
          }
          .disabled(model.pending.contains(target)).accessibilityIdentifier("hidden-reply-check")
          if confirmed {
            StatusRow(tone: .success, Text("Hidden reply status confirmed on X"))
              .accessibilityIdentifier("hidden-reply-confirmed")
          }
          if model.cacheFailed.contains(target) {
            StatusRow(
              tone: .failure,
              Text("The reply status was confirmed, but saved pages could not be updated."))
          }
        } footer: {
          Text("Anyone can still find hidden replies through the hidden replies page.")
        }
      }
      .navigationTitle("Manage reply")
      #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
      #endif
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          ModalCloseButton { dismiss() }.disabled(model.saving.contains(target))
        }
      }
    }
    .presentationDetents([.medium, .large])
    .interactiveDismissDisabled(model.saving.contains(target))
    .task(id: target) { await model.refresh(target) }
    .accessibilityIdentifier("hidden-reply-sheet")
  }
  private func change(_ hidden: Bool) -> some View {
    // Hiding is undone from the same button, so it applies at once.
    Button(hidden ? String(localized: "Hide reply") : String(localized: "Unhide reply")) {
      confirmed = false
      Task { confirmed = await model.change(hidden, target: target) }
    }.disabled(model.pending.contains(target))
      .accessibilityIdentifier("hidden-reply-change")
  }
}
struct HiddenReplyPresentation { let open: (HiddenReplyTarget) -> Void }
