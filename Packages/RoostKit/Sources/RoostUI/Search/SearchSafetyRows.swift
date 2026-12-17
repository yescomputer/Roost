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
        HStack(spacing: ReadingStyle.columnSpacing) {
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
        HStack(spacing: ReadingStyle.columnSpacing) {
          Text("Remove blocked and muted accounts")
          if model.isPending(.blocking) { ProgressView().controlSize(.small) }
        }
      }
      .disabled(!model.writable).accessibilityIdentifier("search-safety-blocking")
    } else if !model.loading {
      StatusRow(tone: .unknown, Text("Search settings unknown"), retry: model.failed ? nil : read)
        .accessibilityIdentifier("search-safety-unknown")
    }
    // One retry, on the status it answers: the failed read, else the unknown values, else the
    // change whose result is unknown.
    if model.failed {
      StatusRow(
        tone: .failure, Text("Could not read search settings from X."),
        retry: model.loading ? nil : retry("Retry"))
    }
    PostActionStatus(
      outcome: model.result?.outcome,
      retry: model.failed || model.value == nil || model.loading ? nil : read)
  }

  private var read: RetryAction { retry("Read again") }
  private func retry(_ title: LocalizedStringKey) -> RetryAction {
    RetryAction(title: title, disabled: model.busy, identifier: "search-safety-check") {
      Task { await model.load() }
    }
  }
}
