import Foundation
import RoostApplication
import RoostDomain
import RoostIdentity
import SwiftUI

struct PostActionStatus: View {
  let outcome: PostActionOutcome?
  /// Inside a menu, which shows only the text of a row.
  var inMenu = false
  /// Reads again when the result is unknown; see `StatusRow`.
  var retry: RetryAction? = nil
  var body: some View {
    // A confirmed change shows in the control itself; how X confirmed it is not the reader's
    // concern, so only an unfinished or refused change says anything.
    switch outcome {
    case .confirmed: EmptyView()
    case .notSent:
      status(.failure, Text("Not sent")).accessibilityIdentifier("post-action-not-sent")
    case .refused(let codes):
      let codeText = codes.map(String.init).joined(separator: ", ")
      status(.failure, Text("X refused this change (\(codeText)).")).accessibilityIdentifier(
        "post-action-refused")
    case .unknown:
      status(.unknown, Text("Result unknown. Check before trying again."), retry: retry)
        .accessibilityIdentifier("post-action-unknown")
    case nil: EmptyView()
    }
  }
  @ViewBuilder private func status(
    _ tone: NoticeTone, _ message: Text, retry: RetryAction? = nil
  ) -> some View {
    if inMenu { message } else { StatusRow(tone: tone, message, retry: retry) }
  }
}

/// X's sensitive media setting as rows of Filters and muting, with how reading and changing
/// it went; the page reads it on opening and again when pulled down.
struct SensitiveMediaRows: View {
  let model: SensitiveMediaSettingsModel
  var body: some View {
    if model.loading {
      StatusRow(working: Text("Loading…")).accessibilityIdentifier("sensitive-settings-loading")
    }
    if let enabled = model.value?.displaySensitiveMedia {
      Toggle(
        isOn: Binding(
          get: { enabled }, set: { value in Task { await model.change(value) } })
      ) {
        HStack(spacing: ReadingStyle.columnSpacing) {
          Text("Display media that may contain sensitive content")
          if model.busy { ProgressView().controlSize(.small) }
        }
      }
      .disabled(!model.writable || model.result?.outcome == .unknown)
      .accessibilityIdentifier("sensitive-settings-toggle")
    }
    // One retry, on the status it answers: the failed read, else the change whose result is
    // unknown, else the value X did not return in full.
    let unknownResult = model.result?.outcome == .unknown
    if !model.loading, !model.failed, !unknownResult,
      model.value?.displaySensitiveMedia == nil || canRetry
    {
      StatusRow(
        tone: .unknown, Text("Sensitive media setting unknown"),
        retry: canRetry ? check("Read again") : nil
      )
      .accessibilityIdentifier("sensitive-settings-unknown")
    }
    if model.value?.canAllow == false {
      Text("X does not allow this account to enable sensitive media.")
        .accessibilityIdentifier("sensitive-settings-not-eligible")
    }
    if model.failed {
      StatusRow(
        tone: .failure, Text("Could not read the setting from X."),
        retry: canRetry ? check("Retry") : nil
      )
      .accessibilityIdentifier("sensitive-settings-failed")
    }
    PostActionStatus(
      outcome: model.result?.outcome,
      retry: canRetry && !model.failed ? check("Read again") : nil)
  }
  private var canRetry: Bool {
    !model.loading
      && (model.failed || model.value == nil || model.result?.outcome == .unknown
        || (model.value?.canAllow != false && !model.writable))
  }
  private func check(_ title: LocalizedStringKey) -> RetryAction {
    RetryAction(title: title, disabled: model.busy, identifier: "sensitive-settings-check") {
      Task { await model.load() }
    }
  }
}

private struct MuteReading: Equatable {
  let conversation: PostIdentity
  let value: Bool?
  let version: PostProjectionVersion?
}
struct ConversationMuteMenu: View {
  let post: PostRowModel
  @Environment(\.postActions.native) private var model
  var body: some View {
    if let model, model.canMute, model.owner == post.owner, let conversation = post.conversation,
      post.id != nil, post.available, !post.readOnlyHistory
    {
      let state = model.muteState(conversation)
      let known = model.muteValue(post)
      let unknown = state?.result?.outcome == .unknown
      ReadingMenu {
        if known == nil {
          Text("Conversation mute status unknown").accessibilityIdentifier(
            "conversation-mute-unknown")
        }
        if known != true {
          Button("Mute this conversation") { Task { await model.changeMute(true, post: post) } }
            .disabled(unknown).accessibilityIdentifier("conversation-mute")
        }
        if known != false {
          Button("Unmute this conversation") { Task { await model.changeMute(false, post: post) } }
            .disabled(unknown).accessibilityIdentifier("conversation-unmute")
        }
        PostActionStatus(outcome: state?.result?.outcome, inMenu: true)
        if unknown {
          Button("Retry muting conversation") {
            Task { await model.changeMute(true, post: post, retryUnknown: true) }
          }
          .accessibilityIdentifier("conversation-mute-retry")
          Button("Retry unmuting conversation") {
            Task { await model.changeMute(false, post: post, retryUnknown: true) }
          }
          .accessibilityIdentifier("conversation-unmute-retry")
        }
      } label: {
        Label("Conversation notifications", systemImage: "bell.slash")
      }
      .disabled(model.isBusy(conversation)).accessibilityIdentifier("conversation-mute-menu")
      .task(
        id: MuteReading(
          conversation: conversation, value: post.conversationMuted,
          version: post.conversationMuteReadVersion)
      ) { await model.restoreMute(post) }
    }
  }
}

struct PostAnalyticsView: View {
  let post: PostIdentity
  var createdAt: Date? = nil
  let owner: AccountRef
  let source: any PostAnalyticsReading
  @Environment(\.postActions.native) private var actions
  @Environment(\.dismiss) private var dismiss
  @State private var model = PostAnalyticsModel()
  var body: some View {
    NavigationStack {
      ReadingList {
        // A failed refresh keeps the numbers already shown, with the failure above them.
        if model.failed, model.value != nil {
          InlineState(failure: Text("Could not read post analytics."), retry: retry)
            .accessibilityIdentifier("post-analytics-failed")
        }
        if let value = model.value {
          ForEach(value.metrics) { metric in
            VStack(alignment: .leading) {
              LabeledContent {
                Text(verbatim: metric.display)
                  .accessibilityIdentifier("post-analytics-value-" + metric.name)
              } label: {
                Text(metricLabel(metric.name))
                  .accessibilityIdentifier("post-analytics-metric-" + metric.name)
              }
              if metric.value == nil {
                Text("X did not provide a numeric value.").font(.caption).foregroundStyle(
                  .secondary
                )
                .accessibilityIdentifier("post-analytics-missing-" + metric.name)
              }
            }
          }
        }
      }
      .overlay { PostAnalyticsState(model: model, retry: retry) }
      .refreshable { await model.load(post, createdAt: createdAt, owner: owner, source: source) }
      .navigationTitle("Post analytics")
      #if canImport(UIKit)
        .navigationBarTitleDisplayMode(.inline)
      #endif
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          ModalCloseButton {
            model.stop()
            dismiss()
          }
        }
      }
    }
    .presentationDetents([.medium, .large])
    .task { await model.load(post, createdAt: createdAt, owner: owner, source: source) }
    .onDisappear { model.stop() }
    .onChange(of: actions?.owner) {
      if actions?.owner != owner {
        model.stop()
        dismiss()
      }
    }
  }
  // Retry follows a failure; a shown result reads again by pulling down.
  private var retry: RetryAction {
    RetryAction(disabled: model.loading, identifier: "post-analytics-retry") {
      Task { await model.load(post, createdAt: createdAt, owner: owner, source: source) }
    }
  }
  private func metricLabel(_ name: String) -> String {
    switch name {
    case "DetailExpands": String(localized: "Detail expands")
    case "Engagements": String(localized: "Engagements")
    case "Follows": String(localized: "Follows")
    case "Impressions": String(localized: "Impressions")
    case "LinkClicks": String(localized: "Link clicks")
    case "ProfileVisits": String(localized: "Profile visits")
    default: name
    }
  }
}

/// The analytics sheet while it has no numbers to show.
private struct PostAnalyticsState: View {
  let model: PostAnalyticsModel
  let retry: RetryAction
  var body: some View {
    ZStack {
      if let value = model.value {
        if value.metrics.isEmpty {
          PageState(empty: Text("No analytics data yet"), systemImage: "chart.bar")
            .accessibilityIdentifier("post-analytics-empty")
        }
      } else if model.failed {
        PageState(failure: Text("Could not read post analytics."), retry: retry)
          .accessibilityIdentifier("post-analytics-failed")
      } else if model.loading {
        PageState(loading: Text("Loading…")).accessibilityIdentifier("post-analytics-loading")
      }
    }
    .pageStateFade([
      model.value == nil, model.value?.metrics.isEmpty == true, model.failed, model.loading,
    ])
  }
}

struct PostRecommendationFeedback: Equatable {
  let position: FeedbackPosition
  let tree: TimelineFeedback
  let model: TimelineFeedbackModel

  nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.position == rhs.position && lhs.tree == rhs.tree && lhs.model === rhs.model
  }
}

struct TimelineFeedbackActions: View {
  let feedback: PostRecommendationFeedback
  var body: some View {
    let state = feedback.model.state(at: feedback.position)
    let busy = feedback.model.isBusy(feedback.position)
    Section("For you feedback") {
      ForEach(feedback.tree.roots.compactMap { feedback.tree.actions[$0] }) { action in
        Button {
          Task { await feedback.model.perform(feedback.position, key: action.id) }
        } label: {
          Text(verbatim: action.prompt)
        }
        .disabled(state?.uncertain == true || busy)
        .accessibilityIdentifier(
          "feedback-action-" + action.id)
      }
    }
  }
}

/// What a For you feedback choice did, in place of the post: the confirmation, then Undo and
/// any follow-up choices as accent text in a column. Each answers taps across a 44 pt row with
/// no gap between them, so neighbouring targets never overlap.
struct TimelineFeedbackControls: View {
  let position: FeedbackPosition
  let model: TimelineFeedbackModel
  var body: some View {
    let state = model.state(at: position)
    let busy = model.isBusy(position)
    VStack(alignment: .leading, spacing: 0) {
      if let action = state?.current {
        Text(verbatim: action.confirmation).accessibilityIdentifier("feedback-confirmation")
          .padding(.bottom, ReadingStyle.inlineGap)
        if action.hasUndo {
          control(Text("Undo")) { Task { await model.perform(position, undo: true) } }
            .disabled(state?.uncertain == true).accessibilityIdentifier("feedback-undo")
        }
        ForEach(state?.choices ?? []) { child in
          control(Text(verbatim: child.prompt)) {
            Task { await model.perform(position, key: child.id) }
          }
          .disabled(state?.uncertain == true).accessibilityIdentifier("feedback-child-" + child.id)
        }
      }
      if let outcome = state?.result?.outcome { PostActionStatus(outcome: outcome) }
      if state?.uncertain == true {
        control(Text("Retry feedback")) {
          Task { await model.perform(position, retryUnknown: true) }
        }
        .accessibilityIdentifier("feedback-retry")
      }
      if state?.restored == false {
        if let text = state?.lastConfirmation { Text(verbatim: text) }
        Text("Undo confirmed. This page has changed.").accessibilityIdentifier(
          "feedback-expired-page")
      }
    }.disabled(busy)
  }
  private func control(_ title: Text, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      title.multilineTextAlignment(.leading).minimumTapTarget(alignment: .leading)
    }
    .buttonStyle(.borderless)
  }
}
