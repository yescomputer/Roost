package import RoostDomain
package import SwiftUI

#if canImport(UIKit)
  import UIKit
#endif

// The app's colours that a reader chooses: the page behind timelines and posts (Dim, Paper) and
// the accent. Status colours are `NoticeTone`'s, always with their symbol, so a green, orange or
// pink accent never reads as a status.

/// Every page sits on the chosen page color: timelines and posts directly, forms and grouped
/// lists through `ReadingForm` / `ReadingList`, whose rows take the theme's grouped surface.
struct ReadingPageBackground: ViewModifier {
  @Environment(\.readingDisplay.pageBackground) private var background
  func body(content: Content) -> some View {
    #if os(iOS)
      // Keep one structural view identity across appearance switches so tabs and pushed pages
      // are not torn down when toggling between custom backgrounds (.dim/.paper) and system ones.
      content.containerBackground(for: .navigation) {
        if let background { background }
      }
    #else
      content
    #endif
  }
}

/// A form on the chosen page: on Dim and Paper the page color shows between the groups and rows
/// sit on the theme's grouped surface; the system appearances keep the system's grouped look.
/// Sheets get the page too, since `ReadingPageBackground` only reaches pushed pages.
package struct ReadingForm<Content: View>: View {
  private let content: Content
  package init(@ViewBuilder content: () -> Content) { self.content = content() }
  package var body: some View {
    Form { content.modifier(ReadingGroupedRows()) }.modifier(ReadingGroupedBackground())
  }
}

/// A grouped list on the chosen page, like `ReadingForm`.
package struct ReadingList<SelectionValue: Hashable, Content: View>: View {
  private let selection: Binding<Set<SelectionValue>>?
  private let content: Content
  package init(selection: Binding<Set<SelectionValue>>, @ViewBuilder content: () -> Content) {
    self.selection = selection
    self.content = content()
  }
  package var body: some View {
    List(selection: selection) { content.modifier(ReadingGroupedRows()) }
      .modifier(ReadingGroupedBackground())
      .modifier(ReadingListReselection())
  }
}

/// A tab's root list (Drafts, History, Messages, Search) returns to its top when its tab is
/// chosen again, as the timelines do; the request only reaches the root page shown.
private struct ReadingListReselection: ViewModifier {
  @Environment(\.readingTopRequest) private var request
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var position = ScrollPosition()
  func body(content: Content) -> some View {
    content
      .scrollPosition($position)
      .onChange(of: request) {
        guard request != nil else { return }
        withAnimation(ReadingStyle.scroll(reduced: reduceMotion)) {
          position.scrollTo(edge: .top)
        }
      }
  }
}
extension ReadingList where SelectionValue == Never {
  package init(@ViewBuilder content: () -> Content) {
    self.selection = nil
    self.content = content()
  }
}

/// Rows of a grouped form or list; rows that set their own background keep it.
private struct ReadingGroupedRows: ViewModifier {
  @Environment(\.readingDisplay.groupedSurface) private var surface
  func body(content: Content) -> some View { content.listRowBackground(surface) }
}

private struct ReadingGroupedBackground: ViewModifier {
  @Environment(\.readingDisplay.pageBackground) private var background
  func body(content: Content) -> some View {
    // One structure for every appearance so switching themes does not rebuild the form.
    content.scrollContentBackground(background == nil ? .automatic : .hidden)
      .background { if let background { background.ignoresSafeArea() } }
  }
}

extension AppAppearance {
  package var colorScheme: ColorScheme? {
    switch self {
    case .system: nil
    case .light, .paper: .light
    case .dark, .dim: .dark
    }
  }
  /// The page behind timelines and posts; nil keeps the system background.
  package var pageBackground: Color? {
    switch self {
    case .system, .light, .dark: nil
    // A soft dark page, lighter than black so cards and separators keep two layers.
    case .dim: Color(red: 0.086, green: 0.098, blue: 0.122)
    // The post image's paper tone; primary text on it stays well above 4.5:1.
    case .paper: Color(red: 0.980, green: 0.965, blue: 0.933)
    }
  }
  /// Rows of forms and grouped lists on the theme's page, one step above it in the same hue (as
  /// the system's grouped cells sit above the grouped background); nil keeps the system's.
  package var groupedSurface: Color? {
    switch self {
    case .system, .light, .dark: nil
    case .dim: Color(red: 0.141, green: 0.157, blue: 0.192)
    case .paper: Color(red: 1.0, green: 0.996, blue: 0.988)
    }
  }
}
extension AccentChoice {
  package var color: Color {
    switch self {
    case .system: .accentColor
    case .indigo: .indigo
    case .teal: .teal
    case .green: .green
    case .orange: .orange
    case .pink: .pink
    }
  }

  #if canImport(UIKit)
    var swatchUIColor: UIColor {
      switch self {
      case .system: UIColor(named: "AccentColor") ?? .systemBlue
      case .indigo: .systemIndigo
      case .teal: .systemTeal
      case .green: .systemGreen
      case .orange: .systemOrange
      case .pink: .systemPink
      }
    }

    /// Pre-rendered original-mode circle so UIKit's `UIMenu` preserves each swatch's color
    /// instead of tinting a template SF Symbol with the active accent color.
    /// The accent as a 16 pt dot. `trailingGap` widens the canvas with clear space after the
    /// dot: a menu's collapsed value sets its image flush against its text and ignores stack
    /// spacing, so the gap has to travel inside the image.
    func swatchImage(colorScheme: ColorScheme, displayScale: CGFloat, trailingGap: CGFloat = 0)
      -> UIImage
    {
      let traits = UITraitCollection { mutableTraits in
        mutableTraits.userInterfaceStyle = colorScheme == .dark ? .dark : .light
        mutableTraits.displayScale = max(displayScale, 1)
      }
      let fill = swatchUIColor.resolvedColor(with: traits)
      let format = UIGraphicsImageRendererFormat(for: traits)
      format.opaque = false
      let dot = CGSize(width: 16, height: 16)
      let size = CGSize(width: dot.width + max(0, trailingGap), height: dot.height)
      let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
        fill.setFill()
        context.cgContext.fillEllipse(in: CGRect(origin: .zero, size: dot))
      }
      return image.withRenderingMode(.alwaysOriginal)
    }
  #endif
}
