package import SwiftUI

/// A sheet's finish control: the system confirm button, keeping "Done" for VoiceOver.
package struct ModalDoneButton: View {
  let action: () -> Void
  package init(action: @escaping () -> Void) { self.action = action }
  package var body: some View {
    Button(role: .confirm, action: action).accessibilityLabel(Text("Done"))
  }
}

/// The action that commits a sheet or a pushed editor from its bar (Save, Search, Apply, Post):
/// the system's prominent confirm button. While it is unavailable its title takes the secondary
/// colour: the system's own is black on dark gray in the dark appearances, hardly readable.
package struct ModalConfirmButton<Label: View>: View {
  private let action: () -> Void
  private let label: Label
  @Environment(\.isEnabled) private var isEnabled

  package init(action: @escaping () -> Void, @ViewBuilder label: () -> Label) {
    self.action = action
    self.label = label()
  }

  package var body: some View {
    // The role never changes: a bar keeps the look its button came with.
    Button(role: .confirm, action: action) {
      if isEnabled { label } else { label.foregroundStyle(Color.secondary) }
    }
  }
}

extension ModalConfirmButton where Label == Text {
  package init(_ title: LocalizedStringKey, action: @escaping () -> Void) {
    self.init(action: action) { Text(title) }
  }
  package init(verbatim title: String, action: @escaping () -> Void) {
    self.init(action: action) { Text(verbatim: title) }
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
  /// action that commits a sheet is `ModalConfirmButton`, which the system draws; this style
  /// would put a second capsule inside the bar's glass.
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
/// asks before it discards, as it did behind the text button. A sheet that only shows something
/// closes with it too; one whose changes apply as they are made ends with `ModalDoneButton`.
/// The mark takes the label colour everywhere, never the accent; over black media it is white.
package struct ModalCloseButton: View {
  let action: () -> Void
  var overMedia = false
  package init(action: @escaping () -> Void) { self.action = action }
  package init(overMedia: Bool, action: @escaping () -> Void) {
    self.action = action
    self.overMedia = overMedia
  }
  package var body: some View {
    Button(role: .close, action: action)
      .tint(overMedia ? .white : .primary)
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

#if os(iOS)
  /// The system Edit button as a bar's secondary tool. While editing it is Done, a filled
  /// button, and takes the accent: the label colour would fill it white in the dark appearances.
  struct SecondaryEditButton: View {
    @Environment(\.editMode) private var editMode
    @Environment(\.readingDisplay.accent) private var accent
    var body: some View {
      EditButton().tint(editMode?.wrappedValue.isEditing == true ? accent : .primary)
    }
  }
#endif
