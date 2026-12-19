import SwiftUI

/// A card or tile the reader taps (a search place, an appearance card) dims at once under the
/// finger and comes back with a fade, as cards do elsewhere (`ReadingPress`). Disabled, it keeps
/// the system's dimmed look.
struct ReadingCardPressStyle: ButtonStyle {
  /// The dim of a press, as on the app's other tappable content (`ReadingPress`).
  static let pressedOpacity: Double = 0.6
  static let disabledOpacity: Double = 0.4
  @Environment(\.isEnabled) private var isEnabled
  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .opacity(
        configuration.isPressed ? Self.pressedOpacity : isEnabled ? 1 : Self.disabledOpacity
      )
      .animation(
        configuration.isPressed ? nil : ReadingStyle.fade, value: configuration.isPressed)
  }
}
