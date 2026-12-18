import SwiftUI

/// Timelines use compact capsules, with a tinted background for the selected title.
/// While the titles fit they spread across the width; once they do not, the row scrolls sideways
/// and keeps the chosen title in view.
struct FeedStrip<ID: Hashable>: View {
  struct Item: Identifiable {
    let id: ID
    let title: Text
    let identifier: String
    var enabled = true
  }
  let items: [Item]
  @Binding var selection: ID
  var selectedAction: ((ID) -> Void)? = nil
  var actionID: ID? = nil
  @State private var available: CGFloat = 0
  @State private var natural: CGFloat = 0
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  /// A title's inset inside its capsule, before any shared-out slack: the strip's own measure,
  /// tighter than the page margin so more titles fit before the row scrolls.
  private static var padding: CGFloat { 14 }
  /// Two capsule insets: a title cut at the end has faded out before the tool beside the strip.
  private static var fadeWidth: CGFloat { 2 * padding }
  private static var glassSlack: CGFloat { ReadingStyle.componentSpacing }
  var body: some View {
    // Space left over when every title fits is shared out as padding, so no title is narrower
    // than its text.
    let extra =
      natural > 0
      ? max(0, (available - ReadingStyle.pageInset - natural) / CGFloat(max(items.count, 1))) : 0
    ScrollViewReader { proxy in
      ScrollView(.horizontal) {
        FloatingGlassGroup(spacing: ReadingStyle.columnSpacing) {
          HStack(spacing: ReadingStyle.columnSpacing) {
            // The VStack keeps ForEach on SwiftUI's fast path; a bare button row did not.
            ForEach(items) { item in VStack { button(item, padding: Self.padding + extra / 2) } }
          }
          // The tint, the weight and the chevron move to the chosen title with motion; the
          // timeline below it changes in its own transaction.
          .animation(ReadingStyle.motion(reduced: reduceMotion), value: selection)
          // Room for the glass to grow and shine when pressed, inside the clip below.
          .padding(.vertical, Self.glassSlack)
          .leavesStatusBarTapToPage()
        }
      }
      // The first title starts at the page's text margin.
      .contentMargins(.leading, ReadingStyle.pageInset, for: .scrollContent)
      .scrollIndicators(.hidden)
      // This horizontal strip is a control, not the page's scrolling content. It must not
      // paint a partial-width navigation-bar backdrop when SwiftUI extends its safe area.
      .scrollEdgeEffectHidden()
      .fixedSize(horizontal: false, vertical: true)
      .clipped()
      // A row that scrolls fades out at its end, so a title cut there reads as more to come.
      .mask {
        HStack(spacing: 0) {
          Rectangle()
          if extra == 0 {
            LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
              .frame(width: Self.fadeWidth)
          }
        }
      }
      // The slack takes no room in the layout.
      .padding(.vertical, -Self.glassSlack)
      .scrollDisabled(extra > 0)
      .onAppear { proxy.scrollTo(selection, anchor: .center) }
      .onChange(of: selection) {
        withAnimation(ReadingStyle.scroll(reduced: reduceMotion)) {
          proxy.scrollTo(selection, anchor: .center)
        }
      }
    }
    .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { available = $0 }
    .background {
      // The row at its natural width, with every title as wide as it is when chosen.
      HStack(spacing: ReadingStyle.columnSpacing) {
        ForEach(items) { item in
          HStack(spacing: ReadingStyle.inlineGap) {
            item.title.font(.subheadline.weight(.semibold)).lineLimit(1).fixedSize()
            if item.id == actionID { Image(systemName: "chevron.down").font(.caption) }
          }.padding(.horizontal, Self.padding)
        }
      }
      .fixedSize().hidden()
      .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { natural = $0 }
    }
  }
  private func button(_ item: Item, padding: CGFloat) -> some View {
    let selected = item.id == selection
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
          item.title.fontWeight(.semibold).hidden()
          item.title.fontWeight(selected ? .semibold : .medium)
            .foregroundStyle(selected ? Color.primary : Color.secondary)
        }
        if item.id == actionID {
          Image(systemName: "chevron.down").font(.caption).opacity(selected ? 1 : 0)

        }
      }
      .font(.subheadline).lineLimit(1).fixedSize()
      .padding(.vertical, ReadingStyle.componentSpacing)
      .padding(.horizontal, padding)
      .modifier(FeedStripCapsule(selected: selected))
      .frame(minHeight: ReadingStyle.minimumTap)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .disabled(!item.enabled)
    // The chosen title is told apart by more than its tint, for VoiceOver as on screen.
    .accessibilityAddTraits(selected ? .isSelected : [])
    .accessibilityIdentifier(item.identifier)
    .id(item.id)
  }
}

/// The strip floats over the timeline in glass: the chosen title in tinted glass, the others in
/// plain glass.
private struct FeedStripCapsule: ViewModifier {
  @Environment(\.readingDisplay.accent) private var readingAccent
  let selected: Bool
  func body(content: Content) -> some View {
    content.floatingGlass(
      in: Capsule(), tint: selected ? readingAccent.opacity(0.3) : nil, interactive: true)
  }
}
