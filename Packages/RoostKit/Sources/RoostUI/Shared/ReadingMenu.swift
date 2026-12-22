package import SwiftUI

/// The app's menu. Its items keep the system's own colours, a label-coloured symbol and red for
/// a destructive item, as the timeline's native menus do: the accent the app sets for controls
/// would otherwise reach every symbol in the menu, a red "Delete" beside a blue bin among them.
/// The button that opens the menu keeps whatever colour its place gives it.
package struct ReadingMenu<Label: View, Content: View>: View {
  private let content: Content
  private let label: Label
  private let primaryAction: (() -> Void)?

  package init(
    @ViewBuilder content: () -> Content, @ViewBuilder label: () -> Label,
    primaryAction: (() -> Void)? = nil
  ) {
    self.content = content()
    self.label = label()
    self.primaryAction = primaryAction
  }

  package var body: some View {
    if let primaryAction {
      Menu {
        content.menuItemColors()
      } label: {
        label
      } primaryAction: {
        primaryAction()
      }
    } else {
      Menu {
        content.menuItemColors()
      } label: {
        label
      }
    }
  }
}

extension ReadingMenu where Label == Text {
  package init(_ title: LocalizedStringKey, @ViewBuilder content: () -> Content) {
    self.init(content: content, label: { Text(title) })
  }
}

extension View {
  /// The system's colours for a menu's items; see `ReadingMenu`.
  func menuItemColors() -> some View { tint(Color?.none) }

  /// A long press's menu with the same item colours as `ReadingMenu`.
  func readingContextMenu<Items: View>(@ViewBuilder _ items: () -> Items) -> some View {
    let items = items()
    return contextMenu { items.menuItemColors() }
  }

  func readingContextMenu<Items: View, Preview: View>(
    @ViewBuilder _ items: () -> Items, @ViewBuilder preview: () -> Preview
  ) -> some View {
    let items = items()
    return contextMenu(menuItems: { items.menuItemColors() }, preview: preview)
  }
}
