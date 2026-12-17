package import SwiftUI

/// What a bottom notice reports, named by its symbol as well as its color.
package enum NoticeTone {
  case success, unknown, failure
  package var symbol: String {
    switch self {
    case .success: "checkmark.circle.fill"
    case .unknown: "questionmark.circle.fill"
    case .failure: "exclamationmark.circle.fill"
    }
  }
  package var color: Color {
    switch self {
    case .success: .green
    case .unknown: .orange
    case .failure: .red
    }
  }
  /// The tap a notice of this tone gives as it arrives.
  var feedback: SensoryFeedback {
    switch self {
    case .success: .success
    case .unknown: .warning
    case .failure: .error
    }
  }
}

/// Persistent and nonmodal; people can keep reading, retry or dismiss at their own pace.
struct FeedbackBanner: View {
  struct Action {
    let title: LocalizedStringKey
    let perform: () -> Void
  }
  let message: String
  var busy = false
  var action: Action? = nil
  var tone = NoticeTone.failure
  /// Closes the notice; nil for one that stays until its own action or page ends it.
  let dismiss: (() -> Void)?
  /// `.overMedia` where the notice floats over photos or video, as in the gallery.
  var glass = FloatingGlass.regular
  @Environment(\.dynamicTypeSize) private var dynamicType
  var body: some View {
    NoticeCardLayout(stacked: dynamicType.isAccessibilitySize, tone: tone, glass: glass) {
      Label {
        Text(verbatim: message).font(.callout)
      } icon: {
        Image(systemName: tone.symbol).foregroundStyle(tone.color)
      }
      .foregroundStyle(Color.primary)
    } actions: {
      if busy {
        ProgressView().frame(minWidth: ReadingStyle.minimumTap, minHeight: ReadingStyle.minimumTap)
      } else if let action {
        Button(action: action.perform) {
          Text(action.title).minimumTapTarget()
        }
        .accessibilityIdentifier("feedback-retry")
      }
      if let dismiss { NoticeDismissButton(identifier: "feedback-dismiss", action: dismiss) }
    }
    .accessibilityElement(children: .contain)
  }
}

/// The one close control on a notice: a secondary × across a 44 pt target.
package struct NoticeDismissButton: View {
  let identifier: String
  let action: () -> Void
  package init(identifier: String, action: @escaping () -> Void) {
    self.identifier = identifier
    self.action = action
  }
  package var body: some View {
    Button(action: action) {
      Label("Dismiss notice", systemImage: "xmark").labelStyle(.iconOnly)
        .foregroundStyle(.secondary)
        .minimumTapTarget()
    }
    .buttonStyle(.plain)
    .accessibilityIdentifier(identifier)
  }
}

/// A bottom notice's message and actions. They share a line while the message fits on one;
/// otherwise, and at accessibility sizes, the message takes the card's width and the actions
/// follow on their own line at the trailing edge, so they never squeeze the text.
struct NoticeCardLayout<Message: View, Actions: View>: View {
  var stacked = false
  /// What the notice reports; its arrival, or a change to another tone, taps once in that tone.
  var tone: NoticeTone? = nil
  var glass = FloatingGlass.regular
  @ViewBuilder let message: Message
  @ViewBuilder let actions: Actions
  var body: some View {
    Group {
      if stacked {
        stackedLayout
      } else {
        ViewThatFits(in: .horizontal) {
          HStack(spacing: 8) {
            message.lineLimit(1)
            Spacer(minLength: 0)
            HStack(spacing: 4) { actions }
          }
          stackedLayout
        }
      }
    }
    .floatingNoticeCard(glass)
    .modifier(NoticeFeedback(tone: tone))
  }
  private var stackedLayout: some View {
    VStack(alignment: .leading, spacing: 0) {
      message.fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 8)
      HStack(spacing: 4) {
        Spacer(minLength: 0)
        actions
      }
    }
  }
}

/// One haptic per notice, by its tone, when the reader has haptics on: success, warning for an
/// unknown result, error for a failure.
private struct NoticeFeedback: ViewModifier {
  let tone: NoticeTone?
  @Environment(\.readingServices.preferences) private var preferences
  @State private var reported: NoticeTone?
  func body(content: Content) -> some View {
    content
      .onChange(of: tone, initial: true) { reported = tone }
      .sensoryFeedback(trigger: reported) { _, new in
        guard let new, preferences?.haptics != false else { return nil }
        return new.feedback
      }
  }
}

extension View {
  /// A bottom notice floats over the content as a glass card, like the floating tab bar under
  /// it: the same side margins, the floating panel's corner, and the glass's own edge and
  /// shadow. The text starts 16 pt in; the trailing × keeps about as much room to the edge
  /// inside its 44 pt target. Over photos or video the card takes the `.overMedia` glass.
  func floatingNoticeCard(_ glass: FloatingGlass = .regular) -> some View {
    let shape = RoundedRectangle(cornerRadius: ReadingStyle.floatingRadius, style: .continuous)
    return padding(.leading, ReadingStyle.groupGap).padding(.trailing, ReadingStyle.inlineGap)
      .padding(.vertical, ReadingStyle.lineGap)
      .frame(maxWidth: ReadingStyle.readingWidth)
      .floatingGlass(in: shape, style: glass)
      .padding(.horizontal, ReadingStyle.pageInset).padding(.bottom, ReadingStyle.columnSpacing)
  }
}
