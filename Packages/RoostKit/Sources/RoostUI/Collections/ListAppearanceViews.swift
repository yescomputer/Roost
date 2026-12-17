import RoostDomain
import RoostIdentity
import SwiftUI

/// Read/write controls used inside the list's one menu; result feedback stays in the header.
struct ListAppearanceActions: View {
  let listID: String
  let owner: AccountRef
  @Environment(\.socialActions.listAppearance) private var model
  var body: some View {
    if let model, model.available, model.owner == owner {
      Group {
        let value = model.states[listID]?.value?.muting
        let title = mutingTitle(value)
        Button(
          title,
          systemImage: value == true ? "eye" : "eye.slash"
        ) {
          Task { await model.changeMuting(value != true, id: listID) }
        }.disabled(!model.canMute(listID)).accessibilityIdentifier("list-muting-toggle")
      }
    }
  }
  private func mutingTitle(_ value: Bool?) -> LocalizedStringKey {
    value == true ? "Show in For you" : "Do not show in For you"
  }
}
/// Result feedback survives menu dismissal and has a normal readable surface.
struct ListAppearanceNotice: View {
  let listID: String
  let owner: AccountRef
  @Environment(\.socialActions.listAppearance) private var model
  var body: some View {
    if let model, model.available, model.owner == owner {
      let state = model.states[listID]
      // A confirmed change already shows in the menu; only reads and failures speak here.
      let reading = state == nil || (model.busy.contains(listID) && state?.value == nil)
      let reported =
        state?.muteResult.map { result in
          if case .confirmed = result.outcome { return false }
          return true
        } ?? false
      // A refresh keeps the shown setting quietly; only a missing or failed one says so.
      if state?.value?.muting == nil || reported || state?.failed == true {
        let retry =
          state.map { state in
            state.failed || state.value?.muting == nil || state.muteResult?.outcome == .unknown
              ? RetryAction(
                disabled: model.busy.contains(listID), identifier: "list-appearance-recheck"
              ) { Task { await model.load(listID, owner: owner) } } : nil
          } ?? nil
        let failed = state?.failed == true
        VStack(alignment: .leading, spacing: 6) {
          if reading {
            StatusRow(working: Text("Loading…"))
          } else if state?.value?.muting == nil {
            StatusRow(
              tone: .unknown, Text("List display setting unknown"), retry: failed ? nil : retry
            )
            .accessibilityIdentifier("list-muting-unknown")
          }
          PostActionStatus(outcome: state?.muteResult?.outcome)
          if failed {
            StatusRow(tone: .failure, Text("Could not read list settings from X."), retry: retry)
          } else if let retry, state?.value?.muting != nil {
            Button(retry.title, action: retry.perform)
              .disabled(retry.disabled).accessibilityIdentifier("list-appearance-recheck")
          }
        }.font(.callout)
      }
    } else {
      StatusRow(tone: .failure, Text("List settings are unavailable."))
    }
  }
}

struct ListBannerNotice: View {
  let listID: String
  let model: ListAppearanceModel
  @State private var confirmingCurrent = false
  var body: some View {
    Group {
      if model.busy.contains(listID) { StatusRow(working: Text("Saving list banner")) }
      if case .confirmed = model.states[listID]?.bannerResult?.outcome {
        StatusRow(tone: .success, Text("Banner saved")).accessibilityIdentifier("list-banner-saved")
      } else {
        PostActionStatus(outcome: model.states[listID]?.bannerResult?.outcome)
      }
      if model.states[listID]?.pending != nil {
        StatusRow(
          tone: .unknown,
          Text("A banner operation needs checking. Roost will not repeat it automatically."))
        // Reading again can only confirm or clear the pending operation; it never re-uploads.
        Button("Read again to check") {
          guard let owner = model.owner else { return }
          Task { await model.load(listID, owner: owner) }
        }.disabled(model.busy.contains(listID)).accessibilityIdentifier("list-banner-check")
        Button("Use current banner") { confirmingCurrent = true }
          .disabled(model.busy.contains(listID)).accessibilityIdentifier("list-banner-use-current")
      }
      if model.states[listID]?.failed == true {
        StatusRow(tone: .failure, Text("Could not read list settings from X."))
      }
    }.confirmationDialog(
      "Keep the banner currently on X?", isPresented: $confirmingCurrent, titleVisibility: .visible
    ) {
      Button("Use current banner") { Task { await model.useCurrent(id: listID) } }
    } message: {
      Text(
        "Roost checks the list again and discards the saved operation without uploading or changing it."
      )
    }
  }
}
