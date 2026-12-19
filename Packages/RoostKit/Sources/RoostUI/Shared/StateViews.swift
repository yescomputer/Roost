package import SwiftUI

// Loading, empty and failed states share these views, so every page reads them alike:
// - `PageState`: a page, or a sheet, with nothing else to show. Centred; a failure retries with
//   the large bordered button.
// - `InlineState`: one part of a page or list that is loading, empty or failed, such as the
//   replies under a post or the next page of a list. Centred footnote text, at least 44 pt tall.
// - `StatusRow`: a status beside the content it is about, such as a settings form's save
//   failure. Leading, footnote text after the status's symbol.
// Every status names itself with a symbol as well as its colour (`NoticeTone`), so it never
// relies on a colour that the reader's accent may share. A row or list retries with text in the
// quiet link colour across a 44 pt target; only a whole page uses the large bordered button.
// A retry always sits on the status it answers, never on a row of its own: "Retry" on a failure,
// and "Read again" on what is only unknown (a value X did not return, a change whose result is
// unknown). A settings page keeps its own state (loading, a read that failed, a save that
// failed) in its last section; a status about one group of settings stays in that group. A
// status inside a row, under the row's title, takes `.labelStyle(.readingInline)` so its symbol
// stays beside its text instead of moving to the list's icon column.

/// The action that tries a failed read or write again.
package struct RetryAction {
  var title: LocalizedStringKey = "Retry"
  var disabled = false
  var identifier: String? = nil
  let perform: () -> Void
  package init(
    title: LocalizedStringKey = "Retry", disabled: Bool = false, identifier: String? = nil,
    perform: @escaping () -> Void
  ) {
    self.title = title
    self.disabled = disabled
    self.identifier = identifier
    self.perform = perform
  }
}

/// A whole page that is loading, has nothing to show, or could not be read.
package struct PageState: View {
  private enum Phase {
    case loading
    case empty(systemImage: String)
    case failure(systemImage: String, retry: RetryAction?)
  }
  private let phase: Phase
  private let title: Text
  private let description: Text?

  /// Loading, with what is being read.
  package init(loading title: Text = Text("Loading…")) {
    phase = .loading
    self.title = title
    description = nil
  }
  package init(empty title: Text, systemImage: String, description: Text? = nil) {
    phase = .empty(systemImage: systemImage)
    self.title = title
    self.description = description
  }
  package init(
    failure title: Text, systemImage: String = NoticeTone.failure.symbol,
    description: Text? = nil, retry: RetryAction? = nil
  ) {
    phase = .failure(systemImage: systemImage, retry: retry)
    self.title = title
    self.description = description
  }

  package var body: some View {
    // An identifier set on the state names it as a whole; its retry keeps its own.
    Group { content }.accessibilityElement(children: .contain)
  }

  @ViewBuilder private var content: some View {
    switch phase {
    case .loading:
      ProgressView { title }
        .loadingReveal()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.vertical, ReadingStyle.groupGap)
    case .empty(let systemImage):
      ContentUnavailableView {
        Label {
          title
        } icon: {
          Image(systemName: systemImage)
        }
      } description: {
        description
      }
    case .failure(let systemImage, let retry):
      ContentUnavailableView {
        Label {
          title
        } icon: {
          Image(systemName: systemImage)
        }
      } description: {
        description
      } actions: {
        if let retry {
          Button(action: retry.perform) { Text(retry.title) }
            .failureRetryStyle()
            .disabled(retry.disabled)
            .accessibilityIdentifier(retry.identifier ?? "page-retry")
        }
      }
    }
  }
}

/// A part of a page or list that is loading, empty or failed: centred footnote text across the
/// column, at least 44 pt tall, so it neither jumps when it changes nor reads as a whole page.
package struct InlineState: View {
  private enum Phase {
    case loading
    case empty
    case failure(RetryAction?)
  }
  private let phase: Phase
  private let message: Text

  package init(loading message: Text = Text("Loading…")) {
    phase = .loading
    self.message = message
  }
  package init(empty message: Text) {
    phase = .empty
    self.message = message
  }
  package init(failure message: Text, retry: RetryAction? = nil) {
    phase = .failure(retry)
    self.message = message
  }

  package var body: some View {
    Group {
      switch phase {
      case .loading:
        HStack(spacing: ReadingStyle.columnSpacing) {
          ProgressView()
          message
        }
        .accessibilityElement(children: .combine)
        // A list's footer keeps its row from the start and fades in only for a slow load, as
        // a page's spinner does.
        .loadingReveal()
      case .empty:
        message
      case .failure(let retry):
        ViewThatFits(in: .horizontal) {
          HStack(spacing: ReadingStyle.columnSpacing) { failure(retry) }
          VStack(spacing: 0) { failure(retry) }
        }
      }
    }
    .font(.footnote).foregroundStyle(.secondary)
    .multilineTextAlignment(.center)
    .frame(maxWidth: .infinity, minHeight: ReadingStyle.minimumTap)
    // As a list row, the separator under it starts at the row's leading edge like its
    // neighbours', not under the first letter of the centred text.
    .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
    // An identifier set on the state names it as a whole; its retry keeps its own.
    .accessibilityElement(children: .contain)
  }

  @ViewBuilder private func failure(_ retry: RetryAction?) -> some View {
    StatusLabel(tone: .failure, message: message)
    if let retry { InlineRetryButton(retry: retry) }
  }
}

/// A status beside what it is about: the status's symbol and colour, then footnote text, with an
/// optional retry at the trailing edge.
package struct StatusRow: View {
  private let tone: NoticeTone?
  private let message: Text
  private let retry: RetryAction?

  package init(tone: NoticeTone, _ message: Text, retry: RetryAction? = nil) {
    self.tone = tone
    self.message = message
    self.retry = retry
  }
  /// Work under way, such as a save or a check with X.
  package init(working message: Text) {
    tone = nil
    self.message = message
    retry = nil
  }

  package var body: some View {
    HStack(spacing: ReadingStyle.columnSpacing) {
      if let tone {
        StatusLabel(tone: tone, message: message)
      } else {
        Label {
          message
        } icon: {
          // A spinner has no text baseline; beside a line of text (`readingInline`) it centres
          // on the line's lowercase letters instead of standing on the baseline.
          ProgressView().controlSize(.small)
            .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + $0.height / 4 }
        }
      }
      if let retry {
        Spacer(minLength: 0)
        InlineRetryButton(retry: retry)
      }
    }
    .font(.footnote).foregroundStyle(.secondary)
    .frame(maxWidth: .infinity, alignment: .leading)
    .accessibilityElement(children: .contain)
  }
}

/// A status's symbol in its colour before its message.
private struct StatusLabel: View {
  let tone: NoticeTone
  let message: Text
  var body: some View {
    Label {
      message.fixedSize(horizontal: false, vertical: true)
    } icon: {
      Image(systemName: tone.symbol).foregroundStyle(tone.color)
    }
  }
}

/// Retry in a row or a list: quiet link text across a 44 pt target, without a capsule around it.
private struct InlineRetryButton: View {
  let retry: RetryAction
  var body: some View {
    Button(action: retry.perform) {
      // The row's secondary style would otherwise reach the button's text.
      Text(retry.title).font(.footnote.weight(.semibold)).foregroundStyle(.tint)
        .minimumTapTarget()
    }
    .buttonStyle(.borderless)
    .readingLinkTint()
    .disabled(retry.disabled)
    .accessibilityIdentifier(retry.identifier ?? "inline-retry")
  }
}

/// Something new since it was last seen, such as unread notifications: a small red dot beside
/// the tab, row or picture it marks, the one unread mark in the app. VoiceOver reads "New" as
/// the marked control's value, so the dot itself stays hidden.
struct UnreadDot: View {
  var diameter: CGFloat = 8
  var body: some View {
    Circle().fill(.red).frame(width: diameter, height: diameter).accessibilityHidden(true)
  }
}

extension View {
  /// A page whose `PageState`s (loading, empty, failed) take turns: one fades into the next
  /// (`ReadingStyle.fade`, kept under Reduce Motion) whenever `phase` changes. Put it on the
  /// container that chooses between them, which stays while they change, and let `phase` cover
  /// every input of that choice.
  func pageStateFade<Phase: Equatable>(_ phase: Phase) -> some View {
    animation(ReadingStyle.fade, value: phase)
  }

  /// One of the pages a stack keeps mounted (Home's timelines, a search's result types), shown
  /// while `selected`. The page left fades out over the one chosen, which shows at once: a page
  /// still opening is not a sudden blank while its skeleton waits, and a kept page does not dip
  /// through the background.
  func keptPage(selected: Bool) -> some View {
    opacity(selected ? 1 : 0)
      .animation(selected ? nil : ReadingStyle.fade, value: selected)
      .zIndex(selected ? 0 : 1)
      .allowsHitTesting(selected)
      .accessibilityHidden(!selected)
  }

  /// A count shown in place (new posts waiting, a profile's followers, a list's members, an
  /// upload's percentage) rolls its digits to the next value of the same thing, with `motion`
  /// keyed on `value`; under Reduce Motion the number fades into the next. A count that moves
  /// to another item (a reused row) must not use it: the row would roll from someone else's.
  func rollingCount(_ value: some BinaryInteger) -> some View {
    modifier(RollingCount(value: Double(value)))
  }

  /// A symbol that names a state the reader switches (grid or list, pinned or not, play or
  /// pause) is replaced with the symbol Replace effect when `state` changes, keyed on it;
  /// under Reduce Motion the symbols fade. Not for a symbol a refresh or a reused row changes.
  func symbolSwap(_ state: some Equatable) -> some View {
    modifier(SymbolSwap(state: state))
  }

  /// What says something is loading (a spinner, a skeleton): hidden for `delay`, then it fades
  /// in, so a quick load never flashes it. Its place is kept from the start, so nothing moves
  /// when it shows.
  func loadingReveal(after delay: Duration = ReadingStyle.loadingDelay) -> some View {
    modifier(LoadingReveal(delay: delay))
  }

  /// A save under way shows as the page's subtitle once it takes long enough to notice,
  /// instead of a row that appears in the form and pushes everything below it; `saved`, such as
  /// an editor's "Draft saved", takes the subtitle once it is done.
  func savingStatus(_ saving: Bool, saved: Text? = nil) -> some View {
    modifier(SavingStatus(saving: saving, saved: saved))
  }
}

private struct RollingCount: ViewModifier {
  let value: Double
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  func body(content: Content) -> some View {
    content
      .contentTransition(reduceMotion ? .opacity : .numericText(value: value))
      .animation(ReadingStyle.motion(reduced: reduceMotion), value: value)
  }
}

private struct SymbolSwap<Value: Equatable>: ViewModifier {
  let state: Value
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  func body(content: Content) -> some View {
    content
      .contentTransition(reduceMotion ? .opacity : .symbolEffect(.replace))
      .animation(ReadingStyle.motion(reduced: reduceMotion), value: state)
  }
}

private struct LoadingReveal: ViewModifier {
  let delay: Duration
  @State private var shown = false
  func body(content: Content) -> some View {
    content
      .opacity(shown ? 1 : 0)
      .task {
        do { try await Task.sleep(for: delay) } catch { return }
        withAnimation(ReadingStyle.fade) { shown = true }
      }
  }
}

private struct SavingStatus: ViewModifier {
  let saving: Bool
  let saved: Text?
  @State private var shown = false
  private var subtitle: Text {
    if shown { return Text("Saving…") }
    return saving ? Text(verbatim: "") : saved ?? Text(verbatim: "")
  }
  func body(content: Content) -> some View {
    content
      .navigationSubtitle(subtitle)
      .task(id: saving) {
        guard saving else {
          shown = false
          return
        }
        do { try await Task.sleep(for: ReadingStyle.loadingDelay) } catch { return }
        shown = true
      }
  }
}
