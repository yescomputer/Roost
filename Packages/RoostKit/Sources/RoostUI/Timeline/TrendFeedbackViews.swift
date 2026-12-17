import Foundation
import RoostDomain
import RoostIdentity
import SwiftUI

struct ExploreTrendRow: View {
  let trend: ExploreTrend
  let position: FeedbackPosition?
  let owner: AccountRef
  @Environment(\.readingServices.trendFeedback) private var feedback
  @Environment(\.openRoute) private var openRoute
  @Environment(\.locale) private var locale
  var body: some View {
    VStack(alignment: .leading, spacing: ReadingStyle.componentSpacing) {
      HStack(alignment: .top, spacing: ReadingStyle.columnSpacing) {
        if feedback?.states[trend.identity]?.hidden != true {
          if let route {
            Group {
              if let openRoute {
                Button(action: { openRoute.open(route) }) { label }
              } else {
                NavigationLink(value: route) { label }
              }
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("explore-trend-target")
          } else {
            label
          }
          if let feedback, feedback.owner == owner, feedback.available {
            TrendFeedbackControls(
              identity: trend.identity, model: feedback, position: position,
              menu: trend.feedback, menuOnly: true)
          }
        } else {
          Text("Trend hidden").accessibilityIdentifier("explore-trend-hidden")
        }
      }
      if let feedback, feedback.owner == owner, feedback.available {
        TrendFeedbackControls(identity: trend.identity, model: feedback, position: position)
      }
    }
  }
  private var route: AppRoute? {
    switch trend.target {
    case .story(let id): .newsStory(id)
    case .search(let query): .search(query: query, filter: nil)
    case nil: nil
    }
  }
  private var label: some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(verbatim: trend.name).font(.headline)
      if let context = trend.context {
        Text(verbatim: TrendContextFormat.string(context, locale: locale)).font(.caption)
          .foregroundStyle(.secondary)
      }
      if let count = trend.postCount {
        Text(verbatim: count).font(.caption).foregroundStyle(.secondary)
      }
    }.frame(maxWidth: .infinity, minHeight: ReadingStyle.minimumTap, alignment: .leading)
      .contentShape(Rectangle())
  }
}

struct TrendFeedbackControls: View {
  let identity: ExploreTrend.Identity
  let model: TrendFeedbackModel
  var position: FeedbackPosition? = nil
  var menu: TrendFeedbackMenu? = nil
  var menuOnly = false
  @State private var showingChoices = false
  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      if menuOnly {
        if offersMenu { menuButton }
      } else {
        if let state = model.states[identity] {
          if state.result?.outcome == .unknown {
            StatusRow(
              tone: .unknown,
              Text("Result unknown. This feedback will not be resent automatically."),
              retry: RetryAction(
                title: "Retry feedback", identifier: "trend-feedback-explicit-retry"
              ) { Task { await model.retry(identity) } }
            )
            .accessibilityIdentifier("trend-feedback-unknown")
          } else if state.hidden {
            Button {
              Task { await model.undo(identity) }
            } label: {
              Text("Undo feedback").minimumTapTarget()
            }
            .accessibilityIdentifier("trend-feedback-undo")
          }
          PostActionStatus(outcome: state.result?.outcome)
          if state.restored == false, state.retired {
            StatusRow(
              tone: .unknown, Text("Feedback was undone. Refresh to read the current trends.")
            )
            .accessibilityIdentifier("trend-feedback-refresh-needed")
          }
        }
        if model.failed.contains(identity) {
          StatusRow(tone: .failure, Text("Trend feedback is unavailable."))
            .accessibilityIdentifier("trend-feedback-unavailable")
        }
        if model.busy.contains(identity) || model.reading.contains(identity) {
          ProgressView().controlSize(.small)
        }
      }
    }.font(.caption).disabled(model.busy.contains(identity) || model.reading.contains(identity))
      .confirmationDialog("Trend feedback", isPresented: $showingChoices) {
        if let state = model.states[identity], !state.retired, !state.hidden,
          state.result?.outcome != .unknown
        {
          ForEach(state.menu.choices) { action in
            Button {
              Task { await model.submit(identity, key: action.id) }
            } label: {
              Text(verbatim: action.prompt)
            }
            .accessibilityIdentifier("trend-feedback-" + action.kind.rawValue)
          }
        }
      }
  }
  private var offersMenu: Bool {
    guard let state = model.states[identity] else { return true }
    return !state.hidden && state.result?.outcome != .unknown
      && (!state.retired || position?.generation != state.position.generation)
  }
  private var menuLabel: some View {
    Label("Trend feedback", systemImage: "ellipsis").labelStyle(.iconOnly)
      .minimumTapTarget()
      .foregroundStyle(PostActionBar.actionColor)
  }
  @ViewBuilder private var menuButton: some View {
    if let position {
      if let choices = menu?.choices ?? model.states[identity]?.menu.choices {
        Menu {
          Section("Trend feedback") {
            ForEach(choices) { action in
              Button {
                Task {
                  await model.submit(identity, choice: action, at: position)
                }
              } label: {
                Text(verbatim: action.prompt)
              }
              .accessibilityIdentifier("trend-feedback-" + action.kind.rawValue)
            }
          }
        } label: {
          menuLabel
        }
        .accessibilityIdentifier("trend-feedback-menu")
      } else {
        // Cached rows omit feedback credentials. Read their current choices only on demand.
        Button {
          Task {
            await model.prepare(position, identity: identity)
            showingChoices = model.states[identity] != nil
          }
        } label: {
          menuLabel
        }
        .accessibilityIdentifier("trend-feedback-menu")
      }
    }
  }
}

struct TrendFeedbackHistoryView: View {
  let model: TrendFeedbackModel?
  let owner: AccountRef
  var body: some View {
    if let model, model.owner == owner {
      let states = model.history
      if !states.isEmpty {
        ScrollView {
          VStack(alignment: .leading) {
            ForEach(states, id: \.id) { state in
              Text(verbatim: state.identity.name).font(.caption)
              TrendFeedbackControls(identity: state.identity, model: model)
            }
          }.padding()
        }.frame(maxHeight: 140).accessibilityIdentifier("trend-feedback-retained")
      }
    }
  }
}

nonisolated enum TrendContextFormat {
  static func string(_ context: String, locale: Locale) -> String {
    guard locale.language.languageCode?.identifier == "zh",
      let separator = context.range(of: #"\s+(?:的)?趋势$"#, options: .regularExpression)
    else { return context }
    let topic = String(context[..<separator.lowerBound])
    guard !topic.isEmpty else { return context }
    let subject = topic.hasSuffix("的") ? String(topic.dropLast()) : topic
    return subject + String(localized: "Trend context suffix", defaultValue: "的趋势", locale: locale)
  }
}
