#if canImport(UIKit)
  import RoostDomain
  import SwiftUI

  struct PinnedOrderView: View {
    let draft: PinnedOrderDraft
    let model: PinningModel
    let page: TimelinePageModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicType
    @Environment(\.readingServices.preferences) private var preferences

    @State private var dismissed = false

    private var readFailed: Bool {
      if page.phase == .failed || model.readFailure != nil { return true }
      if case .failed = page.state?.loads[.refresh] { return true }
      return false
    }

    var body: some View {
      ReadingList {
        Section {
          if draft.base != nil {
            ForEach(draft.items.enumerated(), id: \.element.id) { index, item in
              // The row's drag handle reorders; VoiceOver and Switch Control move a row one place
              // at a time with its actions instead of extra buttons in every row.
              HStack(spacing: PinnedTimelineIcon.spacing) {
                if !dynamicType.isAccessibilitySize { PinnedTimelineIcon(item: item) }
                Text(item.title).frame(maxWidth: .infinity, alignment: .leading)
              }
              .accessibilityElement(children: .combine)
              .accessibilityIdentifier("pinned-order-" + item.id)
              .accessibilityActions {
                if canMove, index > 0 {
                  Button("Move up") {
                    draft.move(from: IndexSet(integer: index), to: index - 1)
                  }
                }
                if canMove, index < draft.items.count - 1 {
                  Button("Move down") {
                    draft.move(from: IndexSet(integer: index), to: index + 2)
                  }
                }
              }
            }
            .onMove { draft.move(from: $0, to: $1) }
            .moveDisabled(!canMove)
          }
        } footer: {
          Text("Drag pinned timelines into the order you want on Home.")
        }
        Section {
          status
          if draft.failed {
            StatusRow(
              tone: .unknown,
              Text(
                "The order could not be confirmed. Your changes are kept here. Check the latest order before trying again."
              ))
          }
          if page.cacheWriteFailed {
            StatusRow(
              tone: .unknown,
              Text("The latest order could not be saved on this device. It is still saved on X."))
          }
        }
      }
      .environment(\.editMode, .constant(.active))
      .navigationTitle("Pinned timelines")
      .navigationBarTitleDisplayMode(.inline)
      // Without changes the system back button is the only one; with changes it asks first.
      .modifier(
        UnsavedBackConfirmation(hasChanges: draft.hasChanges, identifier: "pinned-order-back")
      )
      .toolbar {
        ToolbarItem(placement: .confirmationAction) {
          Button("Save", role: .confirm) { Task { await draft.save(model) } }
            .disabled(!draft.canSave(model))
            .accessibilityIdentifier("save-pinned-order")
        }
      }
      .interactiveDismissDisabled(model.busy || draft.hasChanges)
      .onChange(of: model.items, initial: true) { update() }
      .onChange(of: model.current) { update() }
      .onChange(of: model.complete) { update() }
      .onChange(of: model.owner) { update() }
      .onChange(of: draft.confirmed) { update() }
      // X confirmed the order: one success tap as the page closes.
      .sensoryFeedback(trigger: draft.confirmed != nil) { _, confirmed in
        confirmed && preferences?.haptics != false ? .success : nil
      }
    }

    private var canMove: Bool { !model.busy && draft.confirmed == nil }

    @ViewBuilder private var status: some View {
      LocalRequestCooldownNotice(cooldown: model.cooldown)
      if model.busy {
        StatusRow(working: Text("Saving order…"))
      } else if !model.current {
        if readFailed {
          StatusRow(
            tone: .failure,
            Text("Couldn't read the latest pinned timelines. Your changes are kept here."),
            retry: RetryAction(disabled: model.cooldown.waiting) { model.requestFresh() })
        } else {
          StatusRow(working: Text("Reading pinned timelines…"))
        }
      } else if !model.complete {
        StatusRow(
          tone: .unknown,
          Text("Some pinned timelines could not be read. Refresh before changing their order."),
          retry: RetryAction(disabled: model.cooldown.waiting) { model.requestFresh() })
      } else if let confirmed = draft.confirmed, confirmed != model.targets {
        StatusRow(
          tone: .unknown,
          Text(
            "X confirmed the saved order, but it has changed since. Close and reopen to edit the latest order."
          ))
      } else if let base = draft.base, base != model.targets {
        StatusRow(
          tone: .unknown,
          Text(
            "Pinned timelines changed while you were editing. Load the latest order to continue."))
        Button("Load latest order") { draft.load(model) }
      } else if model.items.count < 2 {
        InlineState(empty: Text("Pin at least two timelines to change their order here."))
      }
    }

    private func dismissOnce() {
      guard !dismissed else { return }
      dismissed = true
      dismiss()
    }

    private func update() {
      guard !dismissed else { return }
      guard model.owner == draft.owner else {
        dismissOnce()
        return
      }
      if draft.base == nil { draft.load(model) }
      // X's acknowledgement of the order is the confirmation; no read has to follow it.
      if draft.confirmed != nil { dismissOnce() }
    }
  }
#endif
