import RoostDomain
import RoostIdentity
import SwiftUI

/// X's two search settings, as rows of the Search section on Timelines and search. That page
/// binds the model to its account and reads the values.
struct SearchSafetyRows: View {
  let model: SearchSafetyModel
  var body: some View {
    if model.loading {
      StatusRow(working: Text("Loading…")).accessibilityIdentifier("search-safety-loading")
    }
    if let value = model.value {
      Toggle(
        isOn: Binding(
          get: { value.optInFiltering },
          set: { enabled in Task { await model.change(.filtering, enabled: enabled) } })
      ) {
        HStack(spacing: 8) {
          Text("Hide sensitive content")
          if model.isPending(.filtering) { ProgressView().controlSize(.small) }
        }
      }
      .disabled(!model.writable).accessibilityIdentifier("search-safety-filtering")
      Toggle(
        isOn: Binding(
          get: { value.optInBlocking },
          set: { enabled in Task { await model.change(.blocking, enabled: enabled) } })
      ) {
        HStack(spacing: 8) {
          Text("Remove blocked and muted accounts")
          if model.isPending(.blocking) { ProgressView().controlSize(.small) }
        }
      }
      .disabled(!model.writable).accessibilityIdentifier("search-safety-blocking")
    } else if !model.loading {
      Text("Search settings unknown").accessibilityIdentifier("search-safety-unknown")
    }
    let retry =
      !model.loading && (model.failed || model.value == nil || model.result?.outcome == .unknown)
      ? RetryAction(disabled: model.busy, identifier: "search-safety-check") {
        Task { await model.load() }
      } : nil
    if model.failed {
      StatusRow(tone: .failure, Text("Could not read search settings from X."), retry: retry)
    }
    PostActionStatus(outcome: model.result?.outcome)
    if !model.failed, let retry {
      Button(retry.title, action: retry.perform)
        .disabled(retry.disabled).accessibilityIdentifier("search-safety-check")
    }
  }
}
