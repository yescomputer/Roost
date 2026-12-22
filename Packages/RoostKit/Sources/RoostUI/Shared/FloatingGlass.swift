import SwiftUI

/// Where Liquid Glass goes, and where it does not:
/// - Glass: what floats over the content without scrolling with it. Home's timelines capsule in
///   the navigation bar, a strip of choices over a page (`FeedStrip`), the composer's tools, the
///   send countdown card, the @ suggestions, the bottom notice cards (`floatingNoticeCard()`),
///   the new-posts capsule, the reading status capsule and the gallery's controls; and the
///   controls laid over media, even in a row (play, ALT, retry), as `.overMedia`. Buttons in the
///   full-screen gallery pass `interactive`; controls inside timeline rows keep the glass still,
///   in SwiftUI and UIKit alike (`OverMediaGlassBackdrop`). A notice card over photos or video,
///   as in the gallery, takes `.overMedia` too (its `glass:`).
/// - No material at all: bars fixed over a page's top or bottom edge. They are `PageStatusBar`s in
///   `pageStatusBars`, a `safeAreaBar` whose content scrolls under them behind the system's scroll
///   edge effect; the UIKit lists get the same edge through their additional safe area. Section
///   controls pinned inside such a list stand on the page's own colour up to the screen's top.
/// - Plain: rows, cards and passive badges that scroll with the content. A video's length, "1/4"
///   and "+2" keep the dark `mediaBadgeLabel()`; only what acts when tapped turns to glass.
enum FloatingGlass {
  /// A control over the page's content.
  case regular
  /// A control over video or photos: clear glass over a 35% dim, so it stays legible.
  case overMedia
  /// The dim under `.overMedia` glass, in SwiftUI and UIKit alike.
  nonisolated static let overMediaDim: CGFloat = 0.35
  /// The page's colour under a card of text over the page's own text (a bottom notice, the
  /// reading status), so the rows behind it do not read through its words.
  nonisolated static let textBacking: CGFloat = 0.72
}

/// Names a floating glass shape that turns into another in the same `FloatingGlassGroup`, such
/// as the composer's tools capsule and its send countdown card: when one replaces the other in
/// an animation, the glass morphs instead of swapping.
struct FloatingGlassMorph {
  let id: String
  let namespace: Namespace.ID
}

private struct FloatingGlassModifier<S: Shape>: ViewModifier {
  let shape: S
  let style: FloatingGlass
  let tint: Color?
  let interactive: Bool
  let morph: FloatingGlassMorph?
  func body(content: Content) -> some View {
    morphing(glass(content))
      // Controls over media read light on dark in either appearance.
      .environment(\.colorScheme, style == .overMedia ? .dark : colorScheme)
  }
  @ViewBuilder private func morphing(_ glass: some View) -> some View {
    if let morph {
      glass.glassEffectID(morph.id, in: morph.namespace)
    } else {
      glass
    }
  }
  @Environment(\.colorScheme) private var colorScheme
  @ViewBuilder private func glass(_ content: Content) -> some View {
    switch style {
    case .regular:
      content.glassEffect(glass(.regular), in: shape)
    case .overMedia:
      content.background(.black.opacity(FloatingGlass.overMediaDim), in: shape)
        .glassEffect(glass(.clear), in: shape)
    }
  }
  private func glass(_ base: Glass) -> Glass {
    var glass = base
    if let tint { glass = glass.tint(tint) }
    if interactive { glass = glass.interactive() }
    return glass
  }
}

/// Lets neighbouring glass shapes blend as one group.
struct FloatingGlassGroup<Content: View>: View {
  var spacing: CGFloat? = nil
  @ViewBuilder let content: Content
  var body: some View {
    GlassEffectContainer(spacing: spacing) { content }
  }
}

extension View {
  /// Glass that carries text over the page's text; see `FloatingGlass.textBacking`.
  func floatingTextGlass<S: Shape>(in shape: S) -> some View {
    background(.background.opacity(FloatingGlass.textBacking), in: shape).floatingGlass(in: shape)
  }

  func floatingGlass<S: Shape>(
    in shape: S, style: FloatingGlass = .regular, tint: Color? = nil, interactive: Bool = false,
    morph: FloatingGlassMorph? = nil
  ) -> some View {
    modifier(
      FloatingGlassModifier(
        shape: shape, style: style, tint: tint, interactive: interactive, morph: morph))
  }
}
