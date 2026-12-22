package import SwiftUI

/// What a bottom notice reports, named by its symbol as well as its color.
package enum NoticeTone {
  case success, unknown, failure
  nonisolated package var symbol: String {
    switch self {
    case .success: "checkmark.circle.fill"
    case .unknown: "questionmark.circle.fill"
    case .failure: "exclamationmark.circle.fill"
    }
  }
  nonisolated package var color: Color {
    switch self {
    case .success: .green
    case .unknown: .orange
    case .failure: .red
    }
  }
  /// The tap a notice of this tone gives as it arrives. An asynchronous result speaks only
  /// when it went wrong: a success is shown, not felt.
  var haptic: ReadingHaptic? {
    switch self {
    case .success: nil
    case .unknown: .unknown
    case .failure: .failure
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
  /// What the notice is about, such as the post whose like failed; by default its message.
  /// The same notice taps once however many hosts show it (`NoticeHapticLedger`).
  var noticeID: AnyHashable? = nil
  @Environment(\.dynamicTypeSize) private var dynamicType
  var body: some View {
    NoticeCardLayout(
      stacked: dynamicType.isAccessibilitySize, tone: tone,
      noticeID: noticeID ?? AnyHashable(message), glass: glass
    ) {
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
  /// What the notice is about; see `NoticeHapticLedger`.
  var noticeID: AnyHashable? = nil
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
    .modifier(NoticeFeedback(tone: tone, noticeID: noticeID))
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

/// Which notices have tapped. A notice can show in several hosts at once (each loaded tab's
/// stack, another window) and again after a push, a tab switch or a return to the app; it taps
/// once, when the first host shows it. A notice no host has shown for a second taps again when
/// it comes back. Haptics belong to the device, so one ledger serves every scene.
@MainActor final class NoticeHapticLedger {
  static let shared = NoticeHapticLedger()
  private var hosts: [AnyHashable: Int] = [:]
  private var leaving: [AnyHashable: Task<Void, Never>] = [:]

  /// True when no host shows the notice yet: the caller taps.
  func appear(_ key: AnyHashable) -> Bool {
    leaving.removeValue(forKey: key)?.cancel()
    defer { hosts[key, default: 0] += 1 }
    return hosts[key] == nil
  }

  func disappear(_ key: AnyHashable) {
    guard let count = hosts[key] else { return }
    hosts[key] = max(0, count - 1)
    guard count <= 1 else { return }
    leaving[key]?.cancel()
    leaving[key] = Task { [weak self] in
      try? await Task.sleep(for: .seconds(1))
      guard let self, !Task.isCancelled, self.hosts[key] == 0 else { return }
      self.hosts[key] = nil
      self.leaving[key] = nil
    }
  }
}

/// One haptic per notice, by its tone, when the reader has haptics on: a warning for an unknown
/// result, an error for a failure (`NoticeTone.haptic`), once per notice in the app
/// (`NoticeHapticLedger`), never once per host.
private struct NoticeFeedback: ViewModifier {
  private struct Key: Hashable {
    let notice: AnyHashable
    let tone: NoticeTone
  }
  let tone: NoticeTone?
  let noticeID: AnyHashable?
  @State private var held: Key?
  @State private var taps = 0
  private var key: Key? {
    guard let tone, tone.haptic != nil, let noticeID else { return nil }
    return Key(notice: noticeID, tone: tone)
  }
  func body(content: Content) -> some View {
    content
      .onAppear { hold(key) }
      .onChange(of: key) { _, new in hold(new) }
      .onDisappear { hold(nil) }
      .readingHaptic(trigger: taps) { _, _ in tone?.haptic }
  }
  private func hold(_ next: Key?) {
    guard next != held else { return }
    if let held { NoticeHapticLedger.shared.disappear(held) }
    held = next
    if let next, NoticeHapticLedger.shared.appear(next) { taps &+= 1 }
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
      .modifier(NoticeCardGlass(shape: shape, glass: glass))
      .padding(.horizontal, ReadingStyle.pageInset).padding(.bottom, ReadingStyle.columnSpacing)
  }
}

private struct NoticeCardGlass<S: Shape>: ViewModifier {
  let shape: S
  let glass: FloatingGlass
  func body(content: Content) -> some View {
    switch glass {
    case .regular: content.floatingTextGlass(in: shape)
    case .overMedia: content.floatingGlass(in: shape, style: .overMedia)
    }
  }
}
