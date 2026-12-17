import RoostDomain
import RoostIdentity
import RoostPlatform
import SwiftUI

struct SnoozeTopicsView: View {
  let owner: AccountRef
  let preferences: PreferencesModel
  /// Shared by the scene, so opening the page again keeps the catalog of this session.
  let model: SnoozeTopicsModel
  @State private var attempt = 0
  @State private var confirmingReset = false
  private struct Load: Hashable {
    let owner: AccountRef
    let attempt: Int
  }
  private var selected: [String]? { preferences.topicExclusions(for: owner)?.ids }
  private var canWrite: Bool {
    preferences.canWrite(.topicExclusions, owner: owner) && !preferences.saving
  }
  private var topics: [SnoozeTopic] { model.owner == owner ? model.topics : [] }
  private var unknown: Set<String> { Set(selected ?? []).subtracting(topics.map(\.id)) }

  var body: some View {
    ReadingForm {
      if preferences.account != owner || preferences.accountState == .loading {
        StatusRow(working: Text("Loading preferences…"))
      } else if selected == nil {
        Section {
          StatusRow(
            tone: .failure,
            Text(
              "Saved topic choices could not be read. For You will wait until they can be read or reset."
            ),
            retry: preferences.disabledKeys.contains(.topicExclusions)
              ? nil
              : RetryAction(title: "Retry saved choices") { preferences.retryAccount() })
          if preferences.disabledKeys.contains(.topicExclusions) {
            StatusRow(tone: .unknown, Text("Some saved settings require a newer version of Roost."))
          }
        }
      }
      Section {
        if model.owner == owner {
          switch model.state {
          case .idle, .loading: InlineState(loading: Text("Loading topics…"))
          case .failed:
            StatusRow(
              tone: .failure,
              Text("Topics could not be loaded. Your saved choices have been kept."),
              retry: RetryAction { attempt += 1 })
          case .ready:
            if topics.isEmpty {
              InlineState(empty: Text("No topics are available right now."))
            }
            ForEach(topics) { topic in
              Toggle(isOn: selection(topic.id)) { Text(verbatim: topic.label) }
                .disabled(!canWrite || selected == nil)
                .accessibilityIdentifier("snooze-topic-" + topic.id)
            }
            if !unknown.isEmpty {
              StatusRow(
                tone: .unknown,
                Text(
                  "Some saved topics are no longer offered by X. Remove those choices to resume refreshing For You."
                ))
              Button("Remove unavailable choices") {
                preferences.setTopicExclusions(
                  (selected ?? []).filter { !unknown.contains($0) }, owner: owner)
              }
              .disabled(!canWrite).accessibilityIdentifier("snooze-remove-unavailable")
            }
          }
        } else {
          InlineState(loading: Text("Loading topics…"))
        }
      } header: {
        Text("Topics to hide")
      } footer: {
        Text("Selected topics stay hidden from For You on this device. Other feeds are unchanged.")
      }
      Section {
        Button("Reset topic choices", role: .destructive) { confirmingReset = true }
          .disabled(!canWrite || selected?.isEmpty == true)
          .accessibilityIdentifier("snooze-reset")
        if preferences.writeFailed {
          StatusRow(tone: .failure, Text("The setting could not be saved. Please try again."))
        }
      }
    }
    .savingStatus(preferences.saving)
    .navigationTitle("Hidden topics")
    #if os(iOS)
      .navigationBarTitleDisplayMode(.inline)
    #endif
    .alert(
      "Reset topic choices?", isPresented: $confirmingReset
    ) {
      Button("Reset", role: .destructive) { preferences.setTopicExclusions([], owner: owner) }
    } message: {
      Text("All topics can appear again in this account’s For You feed in Roost.")
    }
    .task(id: Load(owner: owner, attempt: attempt)) {
      if attempt == 0 {
        await model.loadIfNeeded(owner: owner)
      } else {
        await model.load(owner: owner)
      }
    }
  }

  private func selection(_ id: String) -> Binding<Bool> {
    Binding(
      get: { selected?.contains(id) == true },
      set: { enabled in
        guard canWrite, let selected else { return }
        var values = Set(selected)
        if enabled { values.insert(id) } else { values.remove(id) }
        preferences.setTopicExclusions(Array(values), owner: owner)
      })
  }
}
