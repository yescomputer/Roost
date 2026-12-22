import SwiftUI

/// Where a `FeedStrip` sits: floating over a page in glass capsules, or in the navigation bar
/// inside one glass capsule its host draws, where only the chosen title is tinted.
enum FeedStripPlacement { case page, navigationBar }

/// Timelines use compact capsules, with a tinted background for the selected title.
/// On a page, while the titles fit they spread across the width; once they do not, the row
/// scrolls sideways and keeps the chosen title in view. In the navigation bar (Home) the row is
/// as wide as its titles, up to the room the bar leaves it.
struct FeedStrip<ID: Hashable>: View {
  struct Item: Identifiable {
    let id: ID
    /// The full name: what VoiceOver reads, and what the row shows on a page.
    let title: Text
    let identifier: String
    var enabled = true
    /// A shorter name for the navigation bar (Chinese 推荐 for 为你推荐); VoiceOver still reads
    /// `title`.
    var barTitle: Text? = nil
    /// The name the row shows: the short one only in the navigation bar.
    func shownTitle(in placement: FeedStripPlacement) -> Text {
      placement == .navigationBar ? barTitle ?? title : title
    }
  }
  let items: [Item]
  @Binding var selection: ID
  var selectedAction: ((ID) -> Void)? = nil
  var actionID: ID? = nil
  var placement: FeedStripPlacement = .page
  @State private var available: CGFloat = 0
  @State private var natural: CGFloat = 0
  /// The row is scrolled past its first title, which fades out at the start as at the end.
  @State private var leftStart = false
  /// The row is scrolled to its last title, which then has nothing after it to fade into.
  @State private var atEnd = false
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  private var inBar: Bool { placement == .navigationBar }
  /// A title's inset inside its capsule, before any shared-out slack: the strip's own measure,
  /// tighter than the page margin so more titles fit before the row scrolls. In the bar the
  /// titles sit closer still, so three show in the room between the account picture and the
  /// bar's buttons.
  private var padding: CGFloat { inBar ? 10 : 14 }
  /// Two capsule insets: a title cut at the end has faded out before the tool beside the strip.
  private var fadeWidth: CGFloat { 2 * padding }
  private var spacing: CGFloat { inBar ? 0 : ReadingStyle.columnSpacing }
  /// Where the first title starts: the page's text margin, or just inside the bar's capsule.
  private var leadingMargin: CGFloat {
    inBar ? ReadingStyle.componentSpacing : ReadingStyle.pageInset
  }
  /// Room above and below for glass capsules to grow and shine when pressed; the bar's plain
  /// titles need none.
  private var glassSlack: CGFloat { inBar ? 0 : ReadingStyle.componentSpacing }
  var body: some View {
    // On a page, space left over when every title fits is shared out as padding, so no title
    // is narrower than its text. In the bar the row hugs its titles instead.
    let extra =
      !inBar && natural > 0
      ? max(0, (available - leadingMargin - natural) / CGFloat(max(items.count, 1))) : 0
    let scrolls = inBar ? natural > 0 && leadingMargin + natural > available + 0.5 : extra == 0
    ScrollViewReader { proxy in
      ScrollView(.horizontal) {
        FloatingGlassGroup(spacing: ReadingStyle.columnSpacing) {
          HStack(spacing: spacing) {
            // The VStack keeps ForEach on SwiftUI's fast path; a bare button row did not.
            ForEach(items) { item in VStack { button(item, padding: padding + extra / 2) } }
          }
          // The tint, the weight and the chevron move to the chosen title with motion; the
          // timeline below it changes in its own transaction.
          .animation(ReadingStyle.motion(reduced: reduceMotion), value: selection)
          // Room for the glass to grow and shine when pressed, inside the clip below.
          .padding(.vertical, glassSlack)
          .leavesStatusBarTapToPage()
        }
      }
      .contentMargins(.leading, leadingMargin, for: .scrollContent)
      .scrollIndicators(.hidden)
      // This horizontal strip is a control, not the page's scrolling content. It must not
      // paint a partial-width navigation-bar backdrop when SwiftUI extends its safe area.
      .scrollEdgeEffectHidden()
      .fixedSize(horizontal: false, vertical: true)
      .clipped()
      .onScrollGeometryChange(for: Bool.self) {
        $0.contentOffset.x + $0.contentInsets.leading > 1
      } action: {
        leftStart = $1
      }
      .onScrollGeometryChange(for: Bool.self) {
        $0.contentOffset.x + $0.containerSize.width >= $0.contentSize.width - 1
      } action: {
        atEnd = $1
      }
      // A row that scrolls fades out where it goes on, so a title cut there reads as more.
      .mask {
        HStack(spacing: 0) {
          LinearGradient(
            colors: [scrolls && leftStart ? .clear : .black, .black], startPoint: .leading,
            endPoint: .trailing
          )
          .frame(width: fadeWidth)
          .animation(ReadingStyle.fade, value: leftStart)
          Rectangle()
          if scrolls {
            LinearGradient(
              colors: [.black, atEnd ? .black : .clear], startPoint: .leading, endPoint: .trailing
            )
            .frame(width: fadeWidth)
            .animation(ReadingStyle.fade, value: atEnd)
          }
        }
      }
      // The slack takes no room in the layout.
      .padding(.vertical, -glassSlack)
      .scrollDisabled(!scrolls)
      // In the bar the row is no wider than its titles.
      .frame(maxWidth: inBar && natural > 0 ? leadingMargin + natural : nil)
      .onAppear { proxy.scrollTo(selection, anchor: .center) }
      .onChange(of: selection) {
        withAnimation(ReadingStyle.scroll(reduced: reduceMotion)) {
          proxy.scrollTo(selection, anchor: .center)
        }
      }
      .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { available = $0 }
    }
    .background {
      // The row at its natural width, with every title as wide as it is when chosen.
      HStack(spacing: spacing) {
        ForEach(items) { item in
          HStack(spacing: ReadingStyle.inlineGap) {
            shown(item).font(.subheadline.weight(.semibold)).lineLimit(1).fixedSize()
            if item.id == actionID { Image(systemName: "chevron.down").font(.caption) }
          }.padding(.horizontal, padding)
        }
      }
      .fixedSize().hidden()
      .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { natural = $0 }
    }
  }
  private func shown(_ item: Item) -> Text { item.shownTitle(in: placement) }
  private func button(_ item: Item, padding: CGFloat) -> some View {
    let selected = item.id == selection
    let title = shown(item)
    return Button {
      if selected, let selectedAction {
        selectedAction(item.id)
      } else {
        selection = item.id
      }
    } label: {
      // The chosen weight is reserved for every title, so choosing one does not move the others.
      HStack(spacing: ReadingStyle.inlineGap) {
        ZStack {
          title.fontWeight(.semibold).hidden()
          title.fontWeight(selected ? .semibold : .medium)
            .foregroundStyle(selected ? Color.primary : Color.secondary)
        }
        if item.id == actionID {
          Image(systemName: "chevron.down").font(.caption).opacity(selected ? 1 : 0)

        }
      }
      .font(.subheadline).lineLimit(1).fixedSize()
      .padding(.vertical, ReadingStyle.componentSpacing)
      .padding(.horizontal, padding)
      .modifier(FeedStripCapsule(selected: selected, placement: placement))
      .frame(minHeight: ReadingStyle.minimumTap)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .disabled(!item.enabled)
    // A shortened title still reads as the timeline's full name.
    .accessibilityLabel(item.title)
    // The chosen title is told apart by more than its tint, for VoiceOver as on screen.
    .accessibilityAddTraits(selected ? .isSelected : [])
    .accessibilityIdentifier(item.identifier)
    .id(item.id)
  }
}

/// On a page the strip floats over the timeline in glass: the chosen title in tinted glass, the
/// others in plain glass. In the navigation bar the titles sit inside one glass capsule, so the
/// chosen one is a tinted fill on it rather than glass on glass.
private struct FeedStripCapsule: ViewModifier {
  /// The chosen title's fill on the bar's glass capsule.
  private static let barTint = 0.22
  @Environment(\.readingDisplay.accent) private var readingAccent
  let selected: Bool
  let placement: FeedStripPlacement
  func body(content: Content) -> some View {
    switch placement {
    case .page:
      content.floatingGlass(
        in: Capsule(), tint: selected ? readingAccent.opacity(0.3) : nil, interactive: true)
    case .navigationBar:
      content.background {
        if selected { Capsule().fill(readingAccent.opacity(Self.barTint)) }
      }
    }
  }
}
