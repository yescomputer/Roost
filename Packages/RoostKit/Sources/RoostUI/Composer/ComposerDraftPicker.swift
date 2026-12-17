#if canImport(UIKit)
  import Foundation
  import RoostDomain
  import SwiftUI

  struct ComposerDraftPicker: View {
    let model: ComposerDraftPickerModel
    let chosen: () -> Void
    @Environment(\.dismiss) private var dismiss
    var body: some View {
      NavigationStack {
        ReadingList {
          Section("On-device drafts") {
            ForEach(model.local) { draft in
              Button {
                Task { if await model.select(.local(draft)) { chosen() } }
              } label: {
                HStack(spacing: ReadingStyle.columnSpacing) {
                  DraftRow(draft: draft)
                  if model.selectingChoice == .local(draft) { ProgressView() }
                }
                .contentShape(Rectangle())
              }.buttonStyle(.plain).accessibilityIdentifier(
                "composer-drafts-local-\(draft.id.uuidString)")
            }
            if model.localLoading { InlineState(loading: Text("Loading…")) }
            if model.localFailed || model.unreadable {
              InlineState(
                failure: Text("Drafts could not be read. They are still on this device."),
                retry: retry)
            } else if model.local.isEmpty && !model.localLoading {
              InlineState(empty: Text("No on-device drafts yet"))
            }
          }
          if model.hasRemote {
            Section("X drafts") {
              ForEach(model.remote) { post in
                Button {
                  Task { if await model.select(.remote(post)) { chosen() } }
                } label: {
                  HStack(spacing: ReadingStyle.columnSpacing) {
                    DraftRow(unsent: post)
                    if model.selectingChoice == .remote(post) { ProgressView() }
                  }
                  .contentShape(Rectangle())
                }
                .buttonStyle(.plain).accessibilityIdentifier("composer-drafts-x-\(post.id)")
              }
              if model.remoteLoading { InlineState(loading: Text("Loading…")) }
              if model.remoteFailed {
                InlineState(failure: Text("X drafts could not be read."), retry: retry)
              } else if model.remote.isEmpty && !model.remoteLoading {
                InlineState(empty: Text("No X drafts yet"))
              }
            }
          }
          if model.switchFailed {
            StatusRow(tone: .failure, Text("Couldn't switch drafts. Keep editing and try again."))
              .accessibilityIdentifier("composer-drafts-error")
          }
        }
        .disabled(model.selecting)
        .navigationTitle("Drafts")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .cancellationAction) {
            ModalCloseButton { dismiss() }.disabled(model.selecting)
              .accessibilityIdentifier("composer-drafts-cancel")
          }
        }
      }
      .interactiveDismissDisabled(model.selecting)
      .task { await model.load() }
      .onDisappear { model.stop() }
    }
    private var retry: RetryAction {
      RetryAction(title: "Read again", disabled: model.localLoading || model.remoteLoading) {
        Task { await model.load() }
      }
    }
  }
#endif
