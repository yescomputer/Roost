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
  @Environment(\.readingDisplay.typography) private var typography
  @Environment(\.readingServices.preferences) private var preferences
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
      // Only when it has something to say: an empty line would still space the row apart.
      if let feedback, feedback.owner == owner, feedback.available,
        feedback.showsStatus(trend.identity)
      {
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
  /// As X lists a trend: its context and post count on one line, then its name, in the post
  /// rows' sizes so the in-app text size scales them together.
  private var label: some View {
    VStack(alignment: .leading, spacing: ReadingStyle.lineGap) {
      let details = [
        trend.context.map { TrendContextFormat.string($0, locale: locale) },
        trend.postCount.map {
          TrendPostCountFormat.string(
            $0, style: preferences?.countDisplay ?? .compact, locale: locale)
        },
      ].compactMap(\.self)
      if !details.isEmpty {
        Text(verbatim: details.joined(separator: " · ")).font(typography.metadata)
          .foregroundStyle(.secondary)
      }
      Text(verbatim: trend.name).font(typography.name)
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
            PageStatusBarButton("Undo feedback", identifier: "trend-feedback-undo") {
              Task { await model.undo(identity) }
            }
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
    }.disabled(model.busy.contains(identity) || model.reading.contains(identity))
      // Cached rows carry no feedback credentials, so their choices are read on the first tap
      // and offered here; once read, the row's "…" is the same menu as any other row's.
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
        ReadingMenu {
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

/// A hidden trend or an unknown feedback result, as the scene's one bottom notice: undo or retry
/// stay reachable after the trend's row has gone from the page.
struct TrendFeedbackNotice: View {
  let state: TrendFeedbackState
  let model: TrendFeedbackModel
  let dismiss: () -> Void
  var body: some View {
    let busy = model.busy.contains(state.identity) || model.reading.contains(state.identity)
    if state.result?.outcome == .unknown {
      FeedbackBanner(
        message: String(
          localized: "Result unknown. This feedback will not be resent automatically."),
        busy: busy,
        action: .init(title: "Retry feedback") { Task { await model.retry(state.identity) } },
        tone: .unknown, dismiss: dismiss
      )
      .accessibilityIdentifier("trend-feedback-unknown-notice")
    } else {
      FeedbackBanner(
        message: String(localized: "Trend hidden: \(state.identity.name)"), busy: busy,
        action: .init(title: "Undo") { Task { await model.undo(state.identity) } },
        tone: .success, dismiss: dismiss
      )
      .accessibilityIdentifier("trend-feedback-hidden-notice")
    }
  }
}

nonisolated enum TrendContextFormat {
  static func string(_ context: String, locale: Locale) -> String {
    // X starts some with a space (" 时尚・美容 趋势").
    let context = context.trimmingCharacters(in: .whitespacesAndNewlines)
    guard locale.language.languageCode?.identifier == "zh",
      let separator = context.range(of: #"\s+(?:的)?趋势$"#, options: .regularExpression)
    else { return context }
    let topic = String(context[..<separator.lowerBound])
    guard !topic.isEmpty else { return context }
    let subject = topic.hasSuffix("的") ? String(topic.dropLast()) : topic
    let suffix = String(localized: "Trend context suffix", defaultValue: "的趋势", locale: locale)
    // A place X names in Latin letters keeps the space Chinese copy sets there ("California 的趋势").
    let latin = subject.unicodeScalars.last.map { $0.isASCII && $0.properties.isAlphabetic } == true
    return subject + (latin && suffix.first?.isWhitespace != true ? " " : "") + suffix
  }
}

/// X writes a trend's post count as text in its own notation ("19.2K posts", "3,270 条帖子").
/// The number is shown as every other count in Roost is, by the Numbers setting and the app's
/// language (1.9万 in Chinese), with X's noun after it. Text that does not start with a number
/// stays as X wrote it, and so does a number X already shortened when counts are shown in full,
/// since its exact value is not known.
nonisolated enum TrendPostCountFormat {
  static func string(_ text: String, style: CountDisplay, locale: Locale) -> String {
    // ASCII digits: `\d` takes any character with a numeric value, 万 and 亿 among them, so
    // X's "3.4万 条帖子" read as one number and stayed as X wrote it.
    guard
      let match = text.prefixMatch(
        of: /([0-9]{1,3}(?:,[0-9]{3})+|[0-9]+(?:\.[0-9]+)?)(?:\s*([KkMmBb万亿]))?/),
      let base = Double(match.1.replacing(",", with: ""))
    else { return text }
    let rest = text[match.range.upperBound...]
    // "12Kids" is a name, not a count; X's noun follows after a space or in Chinese directly.
    if let next = rest.first, next.isLetter, next.isASCII { return text }
    let multiplier: Double
    switch match.2.map(String.init) {
    case nil: multiplier = 1
    case "K", "k": multiplier = 1e3
    case "M", "m": multiplier = 1e6
    case "B", "b": multiplier = 1e9
    case "万": multiplier = 1e4
    case "亿": multiplier = 1e8
    default: return text
    }
    if match.2 != nil, style == .full { return text }
    let value = base * multiplier
    guard value.isFinite, value < Double(Int.max) else { return text }
    return ReadingCountFormat.string(Int(value.rounded()), style: style, locale: locale) + rest
  }
}
