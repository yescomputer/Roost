package import SwiftUI

#if canImport(UIKit)
  import UIKit
#endif

/// The app's one haptic vocabulary (D34 ④). An event taps once, where it happens: the reader's
/// press, the answer to a question it asked, or the first host to show a notice; never a state
/// value that a refresh, a reuse, a read-back or a rollback can change as well. Nothing taps when
/// the reader has haptics off.
/// - `press`: a light impact as the reader flips a switch (like, bookmark, repost, follow, join,
///   list member, pin, unblock or unmute), or answers yes to one it asked about; adds or removes
///   something by hand (an attachment, a poll, a part of a thread); sends; or starts the send
///   countdown.
/// - `selection`: a value stepped through while it is held, such as the gallery's playback rate.
/// - `unknown`: a warning when the result of a write could not be learned.
/// - `failure`: an error when a write failed.
/// A success is shown, never felt; refreshing, scrolling and reading back are silent.
package enum ReadingHaptic: Sendable {
  case press, selection, unknown, failure

  var feedback: SensoryFeedback {
    switch self {
    case .press: .impact(weight: .light)
    case .selection: .selection
    case .unknown: .warning
    case .failure: .error
    }
  }

  /// Taps now, from the reader's own action: a button, a menu item or an alert's answer, which
  /// may be gone (a menu, a capsule that hides as it is pressed) before a state-driven tap plays.
  @MainActor func play(_ preferences: PreferencesModel?) {
    guard preferences?.haptics != false else { return }
    #if canImport(UIKit)
      ReadingHapticGenerator(self).play()
    #endif
  }
}

extension View {
  /// One `haptic` each time `trigger` changes and `when` holds for the change, if the reader has
  /// haptics on. The trigger is an event (a count the reader's action raises, a notice's arrival),
  /// not a state that a refresh or a rollback can also change.
  func readingHaptic<Trigger: Equatable>(
    _ haptic: ReadingHaptic, trigger: Trigger,
    when condition: @escaping (_ old: Trigger, _ new: Trigger) -> Bool = { _, _ in true }
  ) -> some View {
    readingHaptic(trigger: trigger) { old, new in condition(old, new) ? haptic : nil }
  }

  /// The haptic, if any, that a change of `trigger` plays, if the reader has haptics on.
  func readingHaptic<Trigger: Equatable>(
    trigger: Trigger, _ haptic: @escaping (_ old: Trigger, _ new: Trigger) -> ReadingHaptic?
  ) -> some View {
    modifier(ReadingHapticModifier(trigger: trigger, haptic: haptic))
  }
}

private struct ReadingHapticModifier<Trigger: Equatable>: ViewModifier {
  let trigger: Trigger
  let haptic: (Trigger, Trigger) -> ReadingHaptic?
  @Environment(\.readingServices.preferences) private var preferences
  func body(content: Content) -> some View {
    content.sensoryFeedback(trigger: trigger) { old, new in
      preferences?.haptics == false ? nil : haptic(old, new)?.feedback
    }
  }
}

#if canImport(UIKit)
  /// `ReadingHaptic` for UIKit controls. A control keeps one, attached to itself, and prepares it
  /// on touch down so the tap on release is not late.
  @MainActor final class ReadingHapticGenerator {
    private let haptic: ReadingHaptic
    private let generator: UIFeedbackGenerator

    init(_ haptic: ReadingHaptic, view: UIView? = nil) {
      self.haptic = haptic
      switch haptic {
      case .press:
        generator =
          view.map { UIImpactFeedbackGenerator(style: .light, view: $0) }
          ?? UIImpactFeedbackGenerator(style: .light)
      case .selection:
        generator =
          view.map { UISelectionFeedbackGenerator(view: $0) } ?? UISelectionFeedbackGenerator()
      case .unknown, .failure:
        generator =
          view.map { UINotificationFeedbackGenerator(view: $0) }
          ?? UINotificationFeedbackGenerator()
      }
    }

    func prepare() { generator.prepare() }

    func play() {
      switch (haptic, generator) {
      case (.press, let impact as UIImpactFeedbackGenerator): impact.impactOccurred()
      case (.selection, let selection as UISelectionFeedbackGenerator): selection.selectionChanged()
      case (.unknown, let notification as UINotificationFeedbackGenerator):
        notification.notificationOccurred(.warning)
      case (.failure, let notification as UINotificationFeedbackGenerator):
        notification.notificationOccurred(.error)
      default: break
      }
    }
  }
#endif
