package import RoostDomain
package import SwiftUI

#if canImport(UIKit)
  import UIKit
#endif

// The app's colours that a reader chooses: the page behind timelines and posts (Dim, Paper) and
// the accent. Status colours are `NoticeTone`'s, always with their symbol, so a green, orange or
// pink accent never reads as a status.

/// Timelines and posts sit on the chosen page color; forms and lists keep their own.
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
    func swatchImage(colorScheme: ColorScheme, displayScale: CGFloat) -> UIImage {
      let traits = UITraitCollection { mutableTraits in
        mutableTraits.userInterfaceStyle = colorScheme == .dark ? .dark : .light
        mutableTraits.displayScale = max(displayScale, 1)
      }
      let fill = swatchUIColor.resolvedColor(with: traits)
      let format = UIGraphicsImageRendererFormat(for: traits)
      format.opaque = false
      let size = CGSize(width: 16, height: 16)
      let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
        fill.setFill()
        context.cgContext.fillEllipse(in: CGRect(origin: .zero, size: size))
      }
      return image.withRenderingMode(.alwaysOriginal)
    }
  #endif
}
