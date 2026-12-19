import RoostDomain
import SwiftUI

/// The themes as a row of small pages, so a theme is seen before it is chosen: each card is the
/// theme's page with its grouped surface, lines of text and a touch of the accent; System is
/// half light, half dark. The chosen card has the accent's edge and a check, not colour alone.
/// When the row is wider than the screen it scrolls, starting at the chosen card.
struct AppearanceThemeCards: View {
  let preferences: PreferencesModel
  var body: some View {
    ViewThatFits(in: .horizontal) {
      HStack(alignment: .top, spacing: AppearanceChoiceMetrics.cardSpacing) {
        ForEach(AppAppearance.allCases, id: \.self) { appearance in
          card(appearance).frame(maxWidth: .infinity)
        }
      }
      ScrollViewReader { proxy in
        ScrollView(.horizontal) {
          HStack(alignment: .top, spacing: AppearanceChoiceMetrics.cardSpacing) {
            ForEach(AppAppearance.allCases, id: \.self) { appearance in
              card(appearance).id(appearance)
            }
          }
          .scrollTargetLayout()
        }
        .scrollIndicators(.hidden)
        .onAppear { proxy.scrollTo(preferences.appearance, anchor: .center) }
      }
    }
    .disabled(!preferences.canWrite(.appearance))
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("setting-appearance")
  }

  private func card(_ appearance: AppAppearance) -> some View {
    let selected = preferences.appearance == appearance
    let name = preferenceValue(.appearance, appearance.rawValue)
    return Button {
      guard !selected else { return }
      ReadingHaptic.selection.play(preferences)
      preferences.set(.appearance, value: appearance.rawValue)
    } label: {
      VStack(spacing: ReadingStyle.componentSpacing) {
        AppearanceThemeMiniature(appearance: appearance, selected: selected)
        Text(verbatim: name)
          .font(.footnote.weight(selected ? .semibold : .regular))
          .foregroundStyle(.primary)
          .fixedSize()
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(ReadingCardPressStyle())
    .accessibilityLabel(Text(verbatim: name))
    .accessibilityAddTraits(selected ? .isSelected : [])
    .accessibilityIdentifier("setting-appearance-" + appearance.rawValue)
  }
}

nonisolated enum AppearanceChoiceMetrics {
  /// A theme card: a small page in a phone's proportions, cornered as a standalone control.
  static let cardSize = CGSize(width: 56, height: 84)
  static let cardRadius = ReadingStyle.controlRadius
  static let cardSpacing: CGFloat = 12
  /// The chosen card's accent edge sits this far outside the card.
  static let selectionGap: CGFloat = 3
  static let selectionWidth: CGFloat = 2
  static let swatch: CGFloat = 28
  /// The ring around the chosen accent, with a gap of the page between it and the dot.
  static let ring: CGFloat = 38
}

/// One theme drawn small: its page, a grouped card with two lines on it, two more lines and the
/// accent, in the theme's own colours whatever the app's appearance is now.
private struct AppearanceThemeMiniature: View {
  let appearance: AppAppearance
  let selected: Bool
  @Environment(\.readingDisplay.accent) private var accent
  var body: some View {
    let shape = RoundedRectangle(
      cornerRadius: AppearanceChoiceMetrics.cardRadius, style: .continuous)
    Group {
      if appearance == .system {
        // Light on the leading half, dark on the trailing one.
        ZStack {
          page(.light)
          page(.dark).mask(alignment: .trailing) {
            Rectangle().frame(width: AppearanceChoiceMetrics.cardSize.width / 2)
          }
        }
      } else {
        page(ThemeSwatch(appearance))
      }
    }
    .frame(
      width: AppearanceChoiceMetrics.cardSize.width,
      height: AppearanceChoiceMetrics.cardSize.height
    )
    .clipShape(shape)
    .hairline(in: shape)
    .overlay {
      if selected {
        RoundedRectangle(
          cornerRadius: AppearanceChoiceMetrics.cardRadius + AppearanceChoiceMetrics.selectionGap,
          style: .continuous
        )
        .strokeBorder(.tint, lineWidth: AppearanceChoiceMetrics.selectionWidth)
        .padding(-AppearanceChoiceMetrics.selectionGap)
      }
    }
    .overlay(alignment: .bottomTrailing) {
      if selected {
        Image(systemName: "checkmark.circle.fill")
          .font(.body)
          .symbolRenderingMode(.palette)
          .foregroundStyle(.white, .tint)
          .accessibilityHidden(true)
          .offset(x: 6, y: 6)
      }
    }
    .padding(AppearanceChoiceMetrics.selectionGap)
    .accessibilityHidden(true)
  }

  private func page(_ swatch: ThemeSwatch) -> some View {
    let inner = ReadingStyle.concentric(in: AppearanceChoiceMetrics.cardRadius, inset: 6)
    return VStack(alignment: .leading, spacing: 5) {
      Capsule().fill(swatch.ink.opacity(0.75)).frame(width: 22, height: 4)
      VStack(alignment: .leading, spacing: 4) {
        Capsule().fill(swatch.ink.opacity(0.55)).frame(height: 3)
        Capsule().fill(swatch.ink.opacity(0.3)).frame(width: 24, height: 3)
      }
      .padding(5)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(swatch.surface, in: RoundedRectangle(cornerRadius: inner, style: .continuous))
      Capsule().fill(swatch.ink.opacity(0.3)).frame(height: 3)
      Capsule().fill(swatch.ink.opacity(0.3)).frame(width: 30, height: 3)
      Spacer(minLength: 0)
      Capsule().fill(accent).frame(width: 18, height: 6)
    }
    .padding(6)
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    .background(swatch.page)
  }
}

/// A theme's colours for its card: the page, the grouped rows' surface and the text.
private struct ThemeSwatch {
  let page: Color
  let surface: Color
  let ink: Color
  static let light = ThemeSwatch(
    page: .white, surface: Color(red: 0.949, green: 0.949, blue: 0.969), ink: .black)
  static let dark = ThemeSwatch(
    page: .black, surface: Color(red: 0.110, green: 0.110, blue: 0.118), ink: .white)
  init(page: Color, surface: Color, ink: Color) {
    self.page = page
    self.surface = surface
    self.ink = ink
  }
  init(_ appearance: AppAppearance) {
    let base = appearance.colorScheme == .dark ? Self.dark : Self.light
    page = appearance.pageBackground ?? base.page
    surface = appearance.groupedSurface ?? base.surface
    ink = base.ink
  }
}

/// The accents as a row of dots; the chosen one has a ring around it. The group's heading names
/// the chosen accent.
struct AppearanceAccentSwatches: View {
  let preferences: PreferencesModel
  var body: some View {
    ViewThatFits(in: .horizontal) {
      HStack(spacing: 0) {
        ForEach(AccentChoice.allCases, id: \.self) { choice in
          swatch(choice).frame(maxWidth: .infinity)
        }
      }
      ScrollView(.horizontal) {
        HStack(spacing: ReadingStyle.columnSpacing) {
          ForEach(AccentChoice.allCases, id: \.self) { swatch($0) }
        }
      }
      .scrollIndicators(.hidden)
    }
    .disabled(!preferences.canWrite(.accentColor))
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("setting-accentColor")
  }

  private func swatch(_ choice: AccentChoice) -> some View {
    let selected = preferences.accentColor == choice
    return Button {
      guard !selected else { return }
      ReadingHaptic.selection.play(preferences)
      preferences.set(.accentColor, value: choice.rawValue)
    } label: {
      ZStack {
        if selected {
          Circle().strokeBorder(choice.swatchColor, lineWidth: 2)
            .frame(width: AppearanceChoiceMetrics.ring, height: AppearanceChoiceMetrics.ring)
        }
        Circle().fill(choice.swatchColor)
          .frame(width: AppearanceChoiceMetrics.swatch, height: AppearanceChoiceMetrics.swatch)
          .hairline(in: Circle())
      }
      .frame(minWidth: ReadingStyle.minimumTap, minHeight: ReadingStyle.minimumTap)
      .contentShape(Rectangle())
    }
    .buttonStyle(ReadingCardPressStyle())
    .accessibilityLabel(Text(verbatim: preferenceValue(.accentColor, choice.rawValue)))
    .accessibilityAddTraits(selected ? .isSelected : [])
    .accessibilityIdentifier("setting-accentColor-" + choice.rawValue)
  }
}

extension AccentChoice {
  /// The accent's own colour for its swatch, not the app's current tint.
  var swatchColor: Color {
    #if canImport(UIKit)
      Color(uiColor: swatchUIColor)
    #else
      Color(nsColor: swatchNSColor)
    #endif
  }
}
