import SwiftUI

/// Rows that lead with a symbol (the drawer, Search's places, the settings overview, the bottom
/// bar and timeline editors) put it in one column as wide as the widest symbol they list,
/// `person.3` for Communities, at the symbol's own font. Every title then starts at one edge and
/// no wide symbol reaches out of the column or crowds its title. Menus keep the system's layout.
struct IconColumnLabelStyle: LabelStyle {
  /// The symbol that sets the column's width: the widest one these rows show.
  static let widestSymbol = "person.3"
  var spacing: CGFloat = ReadingStyle.cardInset
  /// The symbols' font where the row sets one apart from its title's (the drawer's places).
  var iconFont: Font? = nil

  func makeBody(configuration: Configuration) -> some View {
    HStack(spacing: spacing) {
      IconColumn(font: iconFont) { configuration.icon }
      configuration.title
        // In a list the separator starts under the title, as under the system's own labels.
        .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
    }
  }
}

/// The symbol over a hidden `person.3` at the same font, so the column takes the wider of the two.
private struct IconColumn<Icon: View>: View {
  let font: Font?
  @ViewBuilder let icon: Icon
  @Environment(\.font) private var inherited
  var body: some View {
    ZStack {
      Image(systemName: IconColumnLabelStyle.widestSymbol).hidden()
      icon
    }
    .font(font ?? inherited)
  }
}

extension LabelStyle where Self == IconColumnLabelStyle {
  static var iconColumn: IconColumnLabelStyle { IconColumnLabelStyle() }
  static func iconColumn(spacing: CGFloat = ReadingStyle.cardInset, iconFont: Font? = nil)
    -> IconColumnLabelStyle
  {
    IconColumnLabelStyle(spacing: spacing, iconFont: iconFont)
  }
}
