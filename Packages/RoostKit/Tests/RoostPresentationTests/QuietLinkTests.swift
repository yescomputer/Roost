import RoostDomain
import Testing

@testable import RoostUI

/// Links in what is read take the accent drawn toward the label colour, and stay findable by
/// colour alone on every page.
struct QuietLinkTests {
  private typealias RGB = QuietLink.RGB
  private static func hex(_ value: UInt32) -> RGB {
    RGB(
      red: Double((value >> 16) & 0xFF) / 255, green: Double((value >> 8) & 0xFF) / 255,
      blue: Double(value & 0xFF) / 255)
  }
  /// The system accents of iOS 26 and the app's own blue, light and dark.
  private static let lightAccents: [UInt32] = [
    0x007AFF, 0x6155F5, 0x00C3D0, 0x34C759, 0xFF8D28, 0xFF2D55,
  ]
  private static let darkAccents: [UInt32] = [
    0x0A84FF, 0x6D7CFF, 0x00D2E0, 0x30D158, 0xFF9230, 0xFF375F,
  ]

  @Test(arguments: AppAppearance.allCases)
  func everyAccentKeepsLinkContrastOnEveryPage(appearance: AppAppearance) {
    for dark in [false, true] where appearance.pageRGB == nil || (appearance == .dim) == dark {
      let page = QuietLink.page(appearance, dark: dark)
      let ink = dark ? QuietLink.white : QuietLink.black
      for accent in (dark ? Self.darkAccents : Self.lightAccents).map(Self.hex) {
        let link = QuietLink.color(accent: accent, page: page, ink: ink)
        // WCAG for links told apart by colour alone: 4.5:1 against the page, 3:1 against text.
        #expect(QuietLink.contrast(link, page) >= 4.5, "\(appearance) \(accent)")
        #expect(QuietLink.contrast(link, ink) >= 3, "\(appearance) \(accent)")
      }
    }
  }

  @Test func theLinkIsQuieterThanTheAccent() {
    for (accent, dark) in [(Self.hex(0x007AFF), false), (Self.hex(0x0A84FF), true)] {
      let ink = dark ? QuietLink.white : QuietLink.black
      let link = QuietLink.color(
        accent: accent, page: QuietLink.page(.system, dark: dark), ink: ink)
      #expect(Self.chroma(link) < Self.chroma(accent) * 0.8)
      // Still the accent's hue: blue stays the strongest channel.
      #expect(link.blue > link.red && link.blue > link.green)
    }
  }

  @Test func oneColourPerAccentAndAppearance() {
    #expect(AccentChoice.teal.linkColor(on: .dim) == AccentChoice.teal.linkColor(on: .dim))
    #expect(AccentChoice.teal.linkColor(on: .dim) != AccentChoice.teal.linkColor(on: .paper))
  }

  private static func chroma(_ c: RGB) -> Double {
    max(c.red, c.green, c.blue) - min(c.red, c.green, c.blue)
  }
}
