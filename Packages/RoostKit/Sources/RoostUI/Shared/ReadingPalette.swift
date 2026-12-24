import Foundation
package import RoostDomain
package import SwiftUI

#if canImport(UIKit)
  import UIKit
#elseif canImport(AppKit)
  import AppKit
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

extension View {
  /// On a wide screen a grouped list keeps its cards in the column of the bars above them and of
  /// timelines (`readingColumn()`) instead of stretching across the page; narrower, it keeps the
  /// system's own margins: a margin of zero there squares the cards off against the edges.
  func groupedReadingColumn() -> some View { modifier(GroupedReadingColumn()) }
}

private struct GroupedReadingColumn: ViewModifier {
  @State private var width: CGFloat = 0
  func body(content: Content) -> some View {
    content
      .contentMargins(.horizontal, wideMargin, for: .scrollContent)
      // The margins count from the list's edge, under any landscape safe area, so the width does
      // too.
      .onGeometryChange(
        for: CGFloat.self,
        of: { $0.size.width + $0.safeAreaInsets.leading + $0.safeAreaInsets.trailing },
        action: { width = $0 })
  }
  private var wideMargin: CGFloat? {
    width > ReadingStyle.readingWidth
      ? (width - ReadingStyle.readingWidth) / 2 + ReadingStyle.pageInset : nil
  }
}

/// Rows of a grouped form or list; rows that set their own background keep it. The system
/// appearances get the system's grouped cell colour as a colour too: a row whose background went
/// from none to a theme's surface stopped following later changes (on the appearance page,
/// System → Paper → Dim kept Paper's light rows under Dim's white text).
private struct ReadingGroupedRows: ViewModifier {
  @Environment(\.readingDisplay.groupedSurface) private var surface
  func body(content: Content) -> some View {
    content.listRowBackground(surface ?? Self.systemSurface)
  }
  private static var systemSurface: Color {
    #if canImport(UIKit)
      Color(uiColor: .secondarySystemGroupedBackground)
    #else
      Color(nsColor: .controlBackgroundColor)
    #endif
  }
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
    case .dim, .paper: pageRGB.map { Color(red: $0.red, green: $0.green, blue: $0.blue) }
    }
  }
  nonisolated var pageRGB: QuietLink.RGB? {
    switch self {
    case .system, .light, .dark: nil
    // A soft dark page, lighter than black so cards and separators keep two layers.
    case .dim: QuietLink.RGB(red: 0.086, green: 0.098, blue: 0.122)
    // The post image's paper tone; primary text on it stays well above 4.5:1.
    case .paper: QuietLink.RGB(red: 0.980, green: 0.965, blue: 0.933)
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
  package nonisolated var color: Color {
    switch self {
    case .system: .accentColor
    case .indigo: .indigo
    case .teal: .teal
    case .green: .green
    case .orange: .orange
    case .pink: .pink
    }
  }

  /// Links in what is read and the interface's small text actions (the colour rule in
  /// `ReadingStyle.swift`): this accent drawn toward the label colour, one colour per accent and
  /// appearance so the reading scope compares equal across body passes.
  package nonisolated func linkColor(on appearance: AppAppearance) -> Color {
    Self.linkColors[QuietLink.Key(accent: self, appearance: appearance)] ?? color
  }
  private nonisolated static let linkColors: [QuietLink.Key: Color] = {
    var colors: [QuietLink.Key: Color] = [:]
    for accent in AccentChoice.allCases {
      for appearance in AppAppearance.allCases {
        colors[QuietLink.Key(accent: accent, appearance: appearance)] = QuietLink.dynamicColor(
          accent: accent, appearance: appearance)
      }
    }
    return colors
  }()

  #if canImport(UIKit)
    nonisolated var swatchUIColor: UIColor {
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

/// The quiet link colour: the accent moved a little toward the label colour and toward grey, then
/// lightened or darkened only as far as it must to stay a link a reader can find by colour alone
/// (WCAG: 4.5:1 against the page and 3:1 against the body text, each with a little margin).
nonisolated enum QuietLink {
  struct RGB: Equatable, Sendable {
    var red: Double
    var green: Double
    var blue: Double
  }
  struct Key: Hashable, Sendable {
    let accent: AccentChoice
    let appearance: AppAppearance
  }
  /// How far the accent moves toward the label colour, then toward a grey of its own lightness.
  static let towardLabel = 0.2
  static let towardGray = 0.3
  static let pageContrast = 4.6
  static let inkContrast = 3.1
  /// The raised surface of a dark sheet (#1C1C1E): links on dark pages also sit on it.
  static let darkSheet = RGB(red: 28 / 255, green: 28 / 255, blue: 30 / 255)
  static let white = RGB(red: 1, green: 1, blue: 1)
  static let black = RGB(red: 0, green: 0, blue: 0)

  /// The link colour for an accent on a page under body text in `ink`.
  static func color(accent: RGB, page: RGB, ink: RGB) -> RGB {
    var quiet = mix(accent, ink, towardLabel)
    quiet = mix(quiet, gray(luminance(quiet)), towardGray)
    let pageL = luminance(page)
    let inkL = luminance(ink)
    // The lightness band that keeps both contrasts: below the page and above the ink on a light
    // page, the other way round on a dark one.
    let darkPage = pageL < inkL
    let pageBound =
      darkPage ? (pageL + 0.05) * pageContrast - 0.05 : (pageL + 0.05) / pageContrast - 0.05
    let inkBound =
      darkPage ? (inkL + 0.05) / inkContrast - 0.05 : (inkL + 0.05) * inkContrast - 0.05
    let low = darkPage ? pageBound : inkBound
    let high = darkPage ? inkBound : pageBound
    let l = luminance(quiet)
    if l > high { return toward(black, from: quiet, luminance: high) }
    if l < low { return toward(white, from: quiet, luminance: low) }
    return quiet
  }

  /// WCAG relative luminance of an sRGB colour.
  static func luminance(_ c: RGB) -> Double {
    func linear(_ v: Double) -> Double {
      v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
    }
    return 0.2126 * linear(c.red) + 0.7152 * linear(c.green) + 0.0722 * linear(c.blue)
  }
  static func contrast(_ a: RGB, _ b: RGB) -> Double {
    let (x, y) = (luminance(a), luminance(b))
    return (max(x, y) + 0.05) / (min(x, y) + 0.05)
  }
  private static func mix(_ a: RGB, _ b: RGB, _ t: Double) -> RGB {
    RGB(
      red: a.red + (b.red - a.red) * t, green: a.green + (b.green - a.green) * t,
      blue: a.blue + (b.blue - a.blue) * t)
  }
  private static func gray(_ luminance: Double) -> RGB {
    let v = luminance <= 0.0031308 ? luminance * 12.92 : 1.055 * pow(luminance, 1 / 2.4) - 0.055
    return RGB(red: v, green: v, blue: v)
  }
  /// The mix toward `end` whose luminance is `target`, found by halving.
  private static func toward(_ end: RGB, from start: RGB, luminance target: Double) -> RGB {
    let rising = luminance(end) > luminance(start)
    var (lower, upper) = (0.0, 1.0)
    for _ in 0..<24 {
      let middle = (lower + upper) / 2
      if (luminance(mix(start, end, middle)) < target) == rising {
        lower = middle
      } else {
        upper = middle
      }
    }
    return mix(start, end, upper)
  }

  /// The page links sit on in this appearance and style: the theme's own page, or the system's
  /// white, or on dark the lighter of black and a sheet's raised surface.
  static func page(_ appearance: AppAppearance, dark: Bool) -> RGB {
    let page = appearance.pageRGB ?? (dark ? black : white)
    guard dark else { return page }
    return luminance(page) > luminance(darkSheet) ? page : darkSheet
  }

  #if canImport(UIKit)
    static func dynamicColor(accent: AccentChoice, appearance: AppAppearance) -> Color {
      Color(
        uiColor: UIColor { traits in
          let dark = traits.userInterfaceStyle == .dark
          let resolved = accent.swatchUIColor.resolvedColor(with: traits).cgColor
          let srgb = CGColorSpace(name: CGColorSpace.sRGB).flatMap {
            resolved.converted(to: $0, intent: .defaultIntent, options: nil)
          }
          let parts = (srgb?.components ?? []).map(Double.init)
          let link = color(
            accent: parts.count >= 3
              ? RGB(red: parts[0], green: parts[1], blue: parts[2])
              : RGB(red: 0, green: 0.478, blue: 1),
            page: page(appearance, dark: dark), ink: dark ? white : black)
          return UIColor(
            red: CGFloat(link.red), green: CGFloat(link.green), blue: CGFloat(link.blue),
            alpha: 1)
        })
    }
  #else
    static func dynamicColor(accent: AccentChoice, appearance: AppAppearance) -> Color {
      Color(
        nsColor: NSColor(name: nil) { shown in
          let dark = shown.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
          var resolved = NSColor.controlAccentColor
          shown.performAsCurrentDrawingAppearance {
            resolved = (accent.swatchNSColor.usingColorSpace(.sRGB)) ?? .systemBlue
          }
          let link = color(
            accent: RGB(
              red: Double(resolved.redComponent), green: Double(resolved.greenComponent),
              blue: Double(resolved.blueComponent)),
            page: page(appearance, dark: dark), ink: dark ? white : black)
          return NSColor(
            srgbRed: CGFloat(link.red), green: CGFloat(link.green), blue: CGFloat(link.blue),
            alpha: 1)
        })
    }
  #endif
}

#if !canImport(UIKit) && canImport(AppKit)
  extension AccentChoice {
    nonisolated var swatchNSColor: NSColor {
      switch self {
      case .system: NSColor(named: "AccentColor") ?? .systemBlue
      case .indigo: .systemIndigo
      case .teal: .systemTeal
      case .green: .systemGreen
      case .orange: .systemOrange
      case .pink: .systemPink
      }
    }
  }
#endif

/// Text that acts when tapped inside what is read, and the interface's small text actions, take
/// the quiet link colour as their tint (`.tint` foregrounds, borderless buttons, `Link`, links in
/// attributed text).
private struct ReadingLinkTint: ViewModifier {
  @Environment(\.readingDisplay.link) private var link
  func body(content: Content) -> some View { content.tint(link) }
}

extension View {
  /// Links and small text actions in the quiet link colour (the colour rule in `ReadingStyle`).
  func readingLinkTint() -> some View { modifier(ReadingLinkTint()) }
  /// A small action in a capsule that is not the page's main action (Message beside Follow,
  /// Retry under a failure): the system bordered button in the label colour.
  func quietCapsuleAction() -> some View { buttonStyle(.bordered).tint(.primary) }
  /// Reads further in a list (Load more, Load later results): a line of text in the quiet link
  /// colour across the column, so the end of a list reads as text rather than as a control.
  func pagingAction() -> some View { buttonStyle(PagingActionStyle()) }
}

private struct PagingActionStyle: ButtonStyle {
  func makeBody(configuration: Configuration) -> some View { Line(configuration: configuration) }
  private struct Line: View {
    let configuration: Configuration
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.readingDisplay) private var display
    var body: some View {
      configuration.label.font(display.typography.secondary)
        .foregroundStyle(isEnabled ? AnyShapeStyle(display.link) : AnyShapeStyle(.tertiary))
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity, minHeight: ReadingStyle.minimumTap)
        .contentShape(Rectangle())
        .opacity(configuration.isPressed ? ReadingCardPressStyle.pressedOpacity : 1)
        .animation(
          configuration.isPressed ? nil : ReadingStyle.fade, value: configuration.isPressed)
    }
  }
}
