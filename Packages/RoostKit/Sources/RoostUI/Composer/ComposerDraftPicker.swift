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
        List {
          Section("On-device drafts") {
            ForEach(model.local) { draft in
              Button {
                Task { if await model.select(.local(draft)) { chosen() } }
              } label: {
                HStack {
                  DraftContentSummary(draft: draft)
                  if model.selectingChoice == .local(draft) { ProgressView() }
                }
              }.foregroundStyle(.primary).accessibilityIdentifier(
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
                  HStack {
                    UnsentRow(post: post).frame(maxWidth: .infinity, alignment: .leading)
                    if model.selectingChoice == .remote(post) { ProgressView() }
                  }
                }
                .foregroundStyle(.primary).accessibilityIdentifier("composer-drafts-x-\(post.id)")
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
            Button("Cancel") { dismiss() }.disabled(model.selecting)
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
  struct DraftContentSummary: View {
    let draft: Draft
    var body: some View {
      let hasText = !draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      VStack(alignment: .leading, spacing: 5) {
        if hasText {
          Text(draft.text).lineLimit(3)
        } else if draft.attachments.isEmpty && draft.poll == nil && draft.videoSource == nil {
          Text("Untitled draft")
        }
        let gifs = draft.attachments.filter { $0.isRemote || $0.contentType == "image/gif" }.count
        let videos = draft.attachments.filter { $0.contentType?.hasPrefix("video/") == true }.count
        let photos = draft.attachments.filter {
          !$0.isRemote && $0.contentType?.hasPrefix("image/") == true
            && $0.contentType != "image/gif"
        }.count
        if photos > 0 {
          Label("Photos: \(photos)", systemImage: "photo").font(hasText ? .subheadline : .body)
            .foregroundStyle(hasText ? Color.secondary : .primary)
        }
        if videos > 0 {
          Label("Videos: \(videos)", systemImage: "video").font(hasText ? .subheadline : .body)
            .foregroundStyle(hasText ? Color.secondary : .primary)
        }
        if gifs > 0 {
          Label("GIFs: \(gifs)", systemImage: "photo.on.rectangle").font(
            hasText ? .subheadline : .body
          )
          .foregroundStyle(hasText ? Color.secondary : .primary)
        }
        let other = draft.attachments.count - photos - videos - gifs
        if other > 0 {
          Label("Attachments: \(other)", systemImage: "paperclip").font(
            hasText ? .subheadline : .body
          )
          .foregroundStyle(hasText ? Color.secondary : .primary)
        }
        if let poll = draft.poll {
          Label("Poll: \(poll.choices.count) options", systemImage: "chart.bar.xaxis")
            .font(hasText ? .subheadline : .body).foregroundStyle(
              hasText ? Color.secondary : .primary)
        }
        if draft.videoSource != nil {
          Label("Video", systemImage: "video")
            .font(hasText ? .subheadline : .body).foregroundStyle(
              hasText ? Color.secondary : .primary)
        }
      }.frame(maxWidth: .infinity, alignment: .leading).multilineTextAlignment(.leading)
    }
  }
#endif
