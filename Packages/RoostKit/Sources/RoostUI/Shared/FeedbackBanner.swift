import SwiftUI

/// What a bottom notice reports, named by its symbol as well as its color.
enum NoticeTone {
  case success, unknown, failure
  var symbol: String {
    switch self {
    case .success: "checkmark.circle.fill"
    case .unknown: "questionmark.circle.fill"
    case .failure: "exclamationmark.circle.fill"
    }
  }
  var color: Color {
    switch self {
    case .success: .green
    case .unknown: .orange
    case .failure: .red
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
  let dismiss: () -> Void
  @Environment(\.dynamicTypeSize) private var dynamicType
  var body: some View {
    NoticeCardLayout(stacked: dynamicType.isAccessibilitySize) {
      Label {
        Text(verbatim: message).font(.callout)
      } icon: {
        Image(systemName: tone.symbol).foregroundStyle(tone.color)
      }
      .foregroundStyle(Color.primary)
    } actions: {
      if busy {
        ProgressView().frame(minWidth: 44, minHeight: 44)
      } else if let action {
        Button(action: action.perform) {
          Text(action.title).minimumTapTarget()
        }
        .accessibilityIdentifier("feedback-retry")
      }
      Button(action: dismiss) {
        Image(systemName: "xmark").foregroundStyle(.secondary)
          .frame(width: 44, height: 44).contentShape(Rectangle())
      }
      .accessibilityLabel(Text("Dismiss notice"))
      .accessibilityIdentifier("feedback-dismiss")
    }
    .accessibilityElement(children: .contain)
  }
}

/// A bottom notice's message and actions. They share a line while the message fits on one;
/// otherwise, and at accessibility sizes, the message takes the card's width and the actions
/// follow on their own line at the trailing edge, so they never squeeze the text.
struct NoticeCardLayout<Message: View, Actions: View>: View {
  var stacked = false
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
    .floatingNoticeCard()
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

extension View {
  /// A bottom notice floats as a card in the safe area: inset from the screen's edges, with
  /// continuous corners, a hairline and a soft shadow, a little above the tab bar. It uses a
  /// plain material; glass belongs to fixed controls.
  func floatingNoticeCard() -> some View {
    let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
    return padding(.leading, 14).padding(.trailing, 4).padding(.vertical, 2)
      .frame(maxWidth: ReadingStyle.readingWidth)
      .background(.regularMaterial, in: shape)
      .overlay { shape.strokeBorder(.separator.opacity(0.6), lineWidth: 0.5) }
      .shadow(color: .black.opacity(0.12), radius: 10, y: 3)
      .padding(.horizontal, 14).padding(.bottom, 8)
  }
}
