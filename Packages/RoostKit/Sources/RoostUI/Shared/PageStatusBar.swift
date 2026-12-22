package import SwiftUI

// A page's fixed top or bottom status (offline, a save that failed, a wait before X can be asked
// again, the host a sheet's web page comes from) is a `PageStatusBar` inside `pageStatusBars`.
// The bars draw no material, fill or divider of their own: `safeAreaBar` lets the system's scroll
// edge effect soften the content scrolling under them, the way it does under the navigation
// bar, in SwiftUI lists and in the UIKit timelines alike. Every bar has the same footnote text,
// leading symbol and vertical padding, so bars that stack line up, and each fades in and out.

/// One status fixed over the edge of a page: its symbol, footnote text and an optional trailing
/// accessory such as a `PageStatusBarButton`.
package struct PageStatusBar<Accessory: View>: View {
  private let symbol: String
  private let symbolColor: Color?
  private let message: Text
  private let accessory: Accessory

  /// A status with its tone's symbol and colour.
  package init(
    tone: NoticeTone, _ message: Text, @ViewBuilder accessory: () -> Accessory = { EmptyView() }
  ) {
    symbol = tone.symbol
    symbolColor = tone.color
    self.message = message
    self.accessory = accessory()
  }
  /// A neutral status, such as a filter in effect or a wait, named by its own symbol.
  package init(
    systemImage: String, _ message: Text,
    @ViewBuilder accessory: () -> Accessory = { EmptyView() }
  ) {
    symbol = systemImage
    symbolColor = nil
    self.message = message
    self.accessory = accessory()
  }

  package var body: some View {
    HStack(spacing: ReadingStyle.columnSpacing) {
      Label {
        message.fixedSize(horizontal: false, vertical: true)
      } icon: {
        Image(systemName: symbol).foregroundStyle(symbolColor ?? .secondary)
          .accessibilityHidden(true)
      }
      Spacer(minLength: 0)
      accessory
    }
    .font(.footnote).foregroundStyle(.secondary)
    .pageStatusBarLayout()
    .transition(.opacity)
    .accessibilityElement(children: .contain)
  }
}

/// The rows of a status that can run long, such as an editor's: its natural height from the
/// first frame, up to `maximumHeight`, past which it scrolls inside the bar instead of covering
/// the page. Each row lays itself out (`pageStatusBarLayout()`).
package struct PageStatusBarStack<Content: View>: View {
  package static var maximumHeight: CGFloat { 180 }
  private let content: Content
  package init(@ViewBuilder _ content: () -> Content) { self.content = content() }
  package var body: some View {
    ViewThatFits(in: .vertical) {
      content
      ScrollView { content }
    }
    // Sized from the rows' own height, not from the room the bar is offered.
    .frame(maxHeight: Self.maximumHeight)
    .fixedSize(horizontal: false, vertical: true)
  }
}

/// A status bar's action: footnote text in the quiet link colour, whose tap target reaches past the bar's padding
/// instead of making the bar taller.
package struct PageStatusBarButton: View {
  let title: LocalizedStringKey
  let identifier: String
  let action: () -> Void
  package init(_ title: LocalizedStringKey, identifier: String, action: @escaping () -> Void) {
    self.title = title
    self.identifier = identifier
    self.action = action
  }
  package var body: some View {
    Button(action: action) {
      Text(title).font(.footnote.weight(.semibold)).foregroundStyle(.tint)
        .overhangingTarget(alignment: .trailing)
    }
    // A bordered-less style clips the target to the text; the plain one keeps its overhang.
    .buttonStyle(.plain)
    .readingLinkTint()
    .accessibilityIdentifier(identifier)
  }
}

package nonisolated enum PageStatusBarMetrics {
  /// The space above and below a status bar's line.
  package static let verticalPadding: CGFloat = 8
}

extension View {
  /// The reading column and vertical padding of a status bar, for a bar with a layout of its own.
  package func pageStatusBarLayout() -> some View {
    padding(.vertical, PageStatusBarMetrics.verticalPadding).readingColumn()
  }

  /// Segments, a sort menu or a search field that switch between pages stacked under them, fixed
  /// over the top edge in the same `safeAreaBar` as status bars: the pages scroll under them
  /// behind the scroll edge effect. A single timeline puts its controls in `sectionControls`
  /// instead. Rows are `componentSpacing` apart and from the bar's edges; each row sets its own
  /// column (`readingColumn()`), so a row of chips can reach the screen's edges.
  package func pageSegments<Segments: View>(@ViewBuilder _ segments: () -> Segments)
    -> some View
  {
    pageBar(edge: .top) {
      VStack(spacing: ReadingStyle.componentSpacing) { segments() }
        .padding(.vertical, ReadingStyle.componentSpacing)
    }
  }

  /// Fixes `bars` over this page's top or bottom edge, where the content scrolls under them
  /// behind the scroll edge effect.
  package func pageStatusBars<Bars: View>(edge: VerticalEdge, @ViewBuilder _ bars: () -> Bars)
    -> some View
  {
    pageBar(edge: edge, bars)
  }

  private func pageBar<Bars: View>(edge: VerticalEdge, @ViewBuilder _ bars: () -> Bars)
    -> some View
  {
    modifier(PageBarModifier(edge: edge, bars: bars()))
  }
}

/// The height of the `pageSegments` and `pageStatusBars` over a page's edges, added up from the
/// outermost bar in. A SwiftUI list or scroll view keeps clear of them through the safe area;
/// a timeline's `UICollectionView` ignores the SwiftUI safe area to reach under the system
/// bars, so it takes these heights as `additionalSafeAreaInsets` instead and its first row
/// starts under the bars, as with the navigation bar. They travel in `readingDisplay.pageBars`;
/// a sheet or a pushed page presented from inside the content under the bars would inherit
/// them, so pages are pushed from outside it (`stackedTimelineNavigation`) and sheets there
/// never hold a timeline.
package nonisolated struct PageBarInsets: Equatable, Sendable {
  package var top: CGFloat = 0
  package var bottom: CGFloat = 0
  package init(top: CGFloat = 0, bottom: CGFloat = 0) {
    self.top = top
    self.bottom = bottom
  }
}

private struct PageBarModifier<Bars: View>: ViewModifier {
  let edge: VerticalEdge
  let bars: Bars
  @State private var height: CGFloat = 0

  func body(content: Content) -> some View {
    content
      .transformEnvironment(\.readingDisplay) { display in
        switch edge {
        case .top: display.pageBars.top += height
        case .bottom: display.pageBars.bottom += height
        }
      }
      .safeAreaBar(edge: edge, spacing: 0) {
        bars.onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { measured in
          let next = measured.isFinite && measured > 0.5 ? measured : 0
          if abs(height - next) > 0.5 { height = next }
        }
      }
  }
}
