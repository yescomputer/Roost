package import SwiftUI

/// A sheet's finish control: the system confirm button, keeping "Done" for VoiceOver.
package struct ModalDoneButton: View {
  let action: () -> Void
  package init(action: @escaping () -> Void) { self.action = action }
  package var body: some View {
    Button(role: .confirm, action: action).accessibilityLabel(Text("Done"))
  }
}

extension View {
  /// Retry under a failure, and any other action beside a page state's one forward action: not a
  /// main action, so a bordered capsule in the label colour (`quietCapsuleAction()`). The large
  /// bordered size is already tall enough to tap, so the label keeps its own size and the
  /// capsule stays wider than tall instead of padding into a blob.
  package func failureRetryStyle() -> some View { quietCapsuleAction().controlSize(.large) }

  /// The one action that moves an empty or unavailable page forward (Create list, Add members,
  /// Find people, Open on X): large and prominent, and an ordinary bordered button while it is
  /// unavailable. Every other action of the same state takes `failureRetryStyle()`, so a page
  /// state has at most one prominent button and all its buttons share one height.
  package func emptyStateAction() -> some View { primaryConfirmation().controlSize(.large) }

  /// The one prominent action in a page's content, such as a poll's Vote. While it is
  /// unavailable it is an ordinary bordered button: the prominent style's disabled look puts
  /// white text on a light gray capsule that is hard to read in light mode. In a toolbar the
  /// action that commits a sheet (Save, Search, Apply, Post) is `Button(role: .confirm)` and
  /// the system draws it; this style would put a second capsule inside the bar's glass.
  package func primaryConfirmation() -> some View { buttonStyle(PrimaryConfirmationStyle()) }
}

/// A style reads the button's own enabled state, wherever `.disabled` sits in the chain.
private struct PrimaryConfirmationStyle: PrimitiveButtonStyle {
  func makeBody(configuration: Configuration) -> some View { Styled(configuration: configuration) }
  private struct Styled: View {
    let configuration: PrimitiveButtonStyleConfiguration
    @Environment(\.isEnabled) private var isEnabled
    var body: some View {
      if isEnabled {
        Button(configuration).buttonStyle(.borderedProminent)
      } else {
        Button(configuration).buttonStyle(.bordered)
      }
    }
  }
}

/// One exit control for composition and viewing sheets, drawn by the system as a close mark in
/// place of a "Cancel" title. Callers keep their own save rules: an editor with unsaved input
/// asks before it discards, as it did behind the text button.
package struct ModalCloseButton: View {
  let action: () -> Void
  package init(action: @escaping () -> Void) { self.action = action }
  package var body: some View {
    Button(role: .close, action: action)
      .keyboardShortcut(.cancelAction)
  }
}

/// A pushed editor with unsaved input swaps its back button for one that asks first. Hiding the
/// system button also stops the edge swipe, which would otherwise drop the input silently.
struct UnsavedBackConfirmation: ViewModifier {
  let hasChanges: Bool
  let identifier: String
  @Environment(\.dismiss) private var dismiss
  @State private var confirming = false
  func body(content: Content) -> some View {
    #if os(iOS)
      content
        .navigationBarBackButtonHidden(hasChanges)
        .toolbar {
          if hasChanges {
            ToolbarItem(placement: .topBarLeading) {
              Button {
                confirming = true
              } label: {
                Label("Back", systemImage: "chevron.left")
              }
              .secondaryToolbarTool()
              .accessibilityIdentifier(identifier)
            }
          }
        }
        .alert("Discard changes?", isPresented: $confirming) {
          Button("Discard changes", role: .destructive) { dismiss() }
          Button("Keep editing", role: .cancel) {}
        }
    #else
      content
    #endif
  }
}
