package import SwiftUI

/// A sheet's finish control. From iOS 26 it is the system confirm button, as Accounts uses;
/// it keeps the name "Done" for VoiceOver.
package struct ModalDoneButton: View {
  let action: () -> Void
  package init(action: @escaping () -> Void) { self.action = action }
  package var body: some View {
    if #available(iOS 26, macOS 26, *) {
      Button(role: .confirm, action: action).accessibilityLabel(Text("Done"))
    } else {
      Button("Done", action: action)
    }
  }
}

extension View {
  /// Retry under a failure. The large bordered size is already tall enough to tap, so the label
  /// keeps its own size and the capsule stays wider than tall instead of padding into a blob.
  package func failureRetryStyle() -> some View { buttonStyle(.bordered).controlSize(.large) }

  /// The action that commits a sheet (Save, Search, Apply, Post) stands out as its primary
  /// action. While it is unavailable it is an ordinary bordered button: the prominent style's
  /// disabled look puts white text on a light gray capsule that is hard to read in light mode.
  func primaryConfirmation() -> some View { buttonStyle(PrimaryConfirmationStyle()) }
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

/// One exit control for composition and viewing sheets; callers retain their save rules.
struct ModalCloseButton: View {
  let action: () -> Void
  var body: some View {
    Group {
      if #available(iOS 26, macOS 26, *) {
        Button(role: .close, action: action)
      } else {
        Button("Close", action: action)
      }
    }.keyboardShortcut(.cancelAction)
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
