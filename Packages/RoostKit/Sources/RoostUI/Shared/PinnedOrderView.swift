#if canImport(UIKit)
  import RoostDomain
  import SwiftUI

  struct PinnedOrderView: View {
    let draft: PinnedOrderDraft
    let model: PinningModel
    let page: TimelinePageModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicType

    @State private var dismissed = false

    private var readFailed: Bool {
      if page.phase == .failed || model.readFailure != nil { return true }
      if case .failed = page.state?.loads[.refresh] { return true }
      return false
    }

    var body: some View {
      List {
        Section {
          if draft.base != nil {
            ForEach(draft.items.enumerated(), id: \.element.id) { index, item in
              let layout =
                dynamicType.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
                : AnyLayout(HStackLayout(spacing: 8))
              layout {
                HStack(spacing: ReadingLayout(.comfortable).columnSpacing) {
                  if !dynamicType.isAccessibilitySize { PinnedTimelineIcon(item: item) }
                  Text(item.title).frame(maxWidth: .infinity, alignment: .leading)
                }
                // At accessibility sizes the title gets the row's full width.
                HStack(spacing: 8) {
                  Button {
                    draft.move(from: IndexSet(integer: index), to: index - 1)
                  } label: {
                    Image(systemName: "arrow.up").frame(
                      width: ReadingStyle.minimumTap, height: ReadingStyle.minimumTap)
                  }
                  .accessibilityIdentifier("pinned-up-" + item.id)
                  .disabled(index == 0)
                  Button {
                    draft.move(from: IndexSet(integer: index), to: index + 2)
                  } label: {
                    Image(systemName: "arrow.down").frame(
                      width: ReadingStyle.minimumTap, height: ReadingStyle.minimumTap)
                  }
                  .accessibilityIdentifier("pinned-down-" + item.id)
                  .disabled(index == draft.items.count - 1)
                }
              }
              .buttonStyle(.borderless)
              .disabled(model.busy || draft.confirmed != nil)
              .accessibilityElement(children: .contain)
              .accessibilityIdentifier("pinned-order-" + item.id)
            }
            .onMove { draft.move(from: $0, to: $1) }
            .moveDisabled(model.busy || draft.confirmed != nil)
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
          Button("Save") { Task { await draft.save(model) } }
            .primaryConfirmation()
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
    }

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
        Text("Pin at least two timelines to change their order here.")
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
