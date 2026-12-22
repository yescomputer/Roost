import RoostDomain
import RoostIdentity
import SwiftUI

#if canImport(UIKit)
  import UIKit
#endif

/// The search page before a search: Explore as the page's main card, the three discovery
/// directories as tiles under one Discover heading, then this device's recent searches. At
/// accessibility sizes the places are the four rows they were, so no title is cut.
struct SearchIdlePage: View {
  let account: AccountRef
  /// Explore's trends already read this session; the page itself reads nothing from X.
  let explore: ExploreFeatures?
  let recent: [RecentSearch]
  let historyFailed: Bool
  let retryHistory: @MainActor () -> Void
  let choose: @MainActor (RecentSearch) -> Void
  let remove: @MainActor (RecentSearch) -> Void
  /// Asks before clearing; the page owns the confirmation.
  let clear: @MainActor () -> Void
  @Environment(\.dynamicTypeSize) private var dynamicType
  @State private var width: CGFloat = 0

  var body: some View {
    ReadingList {
      if dynamicType.isAccessibilitySize {
        SearchPlaceRows()
      } else {
        SearchPlaceCards(account: account, explore: explore)
      }
      if !recent.isEmpty || historyFailed {
        RecentSearchesSection(
          recent: recent, failed: historyFailed, retry: retryHistory, choose: choose,
          remove: remove, clear: clear)
      }
    }
    // On a wide screen the cards keep the column of the result types above them and of the
    // results (`readingColumn()`) instead of stretching across the page; narrower, the grouped
    // list keeps its own margins.
    .contentMargins(.horizontal, wideMargin, for: .scrollContent)
    // The margins count from the list's edge, under any landscape safe area, so the width does too.
    .onGeometryChange(
      for: CGFloat.self,
      of: { $0.size.width + $0.safeAreaInsets.leading + $0.safeAreaInsets.trailing }
    ) { width = $0 }
    .accessibilityIdentifier("search-idle")
  }
  private var wideMargin: CGFloat? {
    width > ReadingStyle.readingWidth
      ? (width - ReadingStyle.readingWidth) / 2 + ReadingStyle.pageInset : nil
  }
}

private nonisolated enum SearchPlaceMetrics {
  /// Explore is one compact row: 66 pt at the default text size (its two lines and padding).
  static let exploreHeight: CGFloat = 64
  static let explorePadding = EdgeInsets(top: 13, leading: 16, bottom: 13, trailing: 16)
  /// Explore's symbol takes a column this wide, so its title starts at one edge.
  static let exploreSymbolWidth: CGFloat = 32
  static let tileHeight: CGFloat = 76
  static let tileSpacing: CGFloat = ReadingStyle.columnSpacing
  /// The accent at Explore's top-leading corner, fading out across the card: faint enough that
  /// the secondary subtitle keeps its contrast on every appearance and accent, and that the
  /// short card does not outweigh the tiles under it.
  static let glowOpacity: (dark: Double, light: Double) = (0.2, 0.1)
  static let edgeOpacity: Double = 0.16
}

/// The places as cards: Explore across the row, then the three directories side by side.
private struct SearchPlaceCards: View {
  let account: AccountRef
  let explore: ExploreFeatures?
  var body: some View {
    Section {
      SearchExploreCard(account: account, explore: explore).searchPlaceRow()
    }
    Section {
      SearchDiscoverTiles().searchPlaceRow()
    } header: {
      Text("Discover")
    }
  }
}

/// At accessibility sizes three tiles cannot hold their titles: the places are rows that lead
/// with their symbol.
private struct SearchPlaceRows: View {
  var body: some View {
    Section {
      NavigationLink(value: AppRoute.explore) {
        Label("Explore", systemImage: "binoculars")
      }.accessibilityIdentifier("open-explore")
      NavigationLink(value: AppRoute.connectPeople) {
        Label("Discover people", systemImage: "person.badge.plus")
      }.accessibilityIdentifier("open-discover-people")
      NavigationLink(value: AppRoute.listDiscovery) {
        Label("Discover lists", systemImage: "list.bullet")
      }.accessibilityIdentifier("open-discover-lists")
      NavigationLink(value: AppRoute.communityDiscovery) {
        Label("Discover communities", systemImage: "person.3")
      }.accessibilityIdentifier("open-discover-communities")
    }
    .labelStyle(.iconColumn)
  }
}

extension View {
  /// A row that draws its own cards: no row fill, separator or inset, so the cards line up with
  /// the grouped rows' edges below them.
  fileprivate func searchPlaceRow() -> some View {
    listRowInsets(EdgeInsets())
      .listRowBackground(Color.clear)
      .listRowSeparator(.hidden)
  }
}

/// Explore leads the page as one compact row: the accent's symbol, its title, and under it the
/// first trends Explore showed this account this session (or what it holds, before it has been
/// opened), on the grouped rows' surface lit faintly with the accent from its corner. It scrolls
/// with the page, so it is not glass (D25).
private struct SearchExploreCard: View {
  let account: AccountRef
  let explore: ExploreFeatures?
  @Environment(\.openRoute) private var openRoute
  var body: some View {
    Button {
      openRoute?.open(.explore)
    } label: {
      HStack(spacing: ReadingStyle.columnSpacing) {
        Image(systemName: "binoculars").font(.title2).foregroundStyle(.tint)
          .frame(width: SearchPlaceMetrics.exploreSymbolWidth)
        VStack(alignment: .leading, spacing: ReadingStyle.lineGap) {
          Text("Explore").font(.headline).foregroundStyle(.primary)
          subtitle.font(ReadingStyle.metadata).foregroundStyle(.secondary)
            .lineLimit(1).truncationMode(.tail)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        Image(systemName: "chevron.right").font(.footnote.weight(.semibold))
          .foregroundStyle(.secondary)
      }
      .multilineTextAlignment(.leading)
      .padding(SearchPlaceMetrics.explorePadding)
      .frame(
        maxWidth: .infinity, minHeight: SearchPlaceMetrics.exploreHeight, alignment: .leading
      )
      .background { SearchPlaceSurface(lit: true) }
      .contentShape(ContainerRelativeShape())
    }
    .buttonStyle(ReadingCardPressStyle())
    .accessibilityIdentifier("open-explore")
  }
  /// Trend names are what Explore holds, not links: one line in the secondary colour.
  private var subtitle: Text {
    let names = trendNames
    return names.isEmpty
      ? Text("Trends and news") : Text(verbatim: names.joined(separator: " · "))
  }
  private var trendNames: [String] {
    guard let explore else { return [] }
    let hidden = Set(
      explore.feedback.owner == account
        ? explore.feedback.states.values.filter(\.hidden).map(\.identity) : [])
    return explore.glance.names(for: account, hiding: hidden)
  }
}

/// Accounts, lists and communities in three tiles of one width. Their names take the larger
/// size when every one fits whole in its third, the smaller one when the widest does not
/// ("Communities" on a 375 pt screen), and when that does not fit either (a narrow screen at a
/// large text size) the tiles stack instead.
private struct SearchDiscoverTiles: View {
  var body: some View {
    ViewThatFits(in: .horizontal) {
      EqualColumns(spacing: SearchPlaceMetrics.tileSpacing) { tiles(.vertical, .subheadline) }
      EqualColumns(spacing: SearchPlaceMetrics.tileSpacing) { tiles(.vertical, .footnote) }
      VStack(spacing: SearchPlaceMetrics.tileSpacing) { tiles(.horizontal, .subheadline) }
    }
  }
  @ViewBuilder private func tiles(_ axis: Axis, _ size: Font) -> some View {
    SearchDiscoverTile(
      title: "Accounts", label: "Discover people", systemImage: "person.badge.plus",
      route: .connectPeople, identifier: "open-discover-people", axis: axis, size: size)
    SearchDiscoverTile(
      title: "Lists", label: "Discover lists", systemImage: "list.bullet",
      route: .listDiscovery, identifier: "open-discover-lists", axis: axis, size: size)
    SearchDiscoverTile(
      title: "Communities", label: "Discover communities", systemImage: "person.3",
      route: .communityDiscovery, identifier: "open-discover-communities", axis: axis, size: size)
  }
}

/// One directory: its symbol in the accent over its short name. The Discover heading above says
/// what the tiles do; VoiceOver reads the whole name.
private struct SearchDiscoverTile: View {
  let title: LocalizedStringKey
  let label: LocalizedStringKey
  let systemImage: String
  let route: AppRoute
  let identifier: String
  let axis: Axis
  let size: Font
  @Environment(\.openRoute) private var openRoute
  var body: some View {
    Button {
      openRoute?.open(route)
    } label: {
      content
        .padding(ReadingStyle.cardInset)
        .frame(
          maxWidth: .infinity, minHeight: axis == .vertical ? SearchPlaceMetrics.tileHeight : nil,
          alignment: .topLeading
        )
        .background { SearchPlaceSurface(lit: false) }
        .contentShape(ContainerRelativeShape())
    }
    .buttonStyle(ReadingCardPressStyle())
    .accessibilityLabel(Text(label))
    .accessibilityIdentifier(identifier)
  }
  @ViewBuilder private var content: some View {
    let symbol = Image(systemName: systemImage).font(.title3).foregroundStyle(.tint)
    let name = Text(title).font(size.weight(.semibold)).foregroundStyle(.primary)
    if axis == .vertical {
      VStack(alignment: .leading, spacing: ReadingStyle.componentSpacing) {
        symbol
        Spacer(minLength: 0)
        name
      }
    } else {
      Label {
        name
      } icon: {
        symbol
      }
      .labelStyle(.iconColumn)
    }
  }
}

/// Columns of one width across the offered row. Its ideal width is that many of its widest
/// subview's, so `ViewThatFits` only chooses it when each subview fits whole in its column.
private struct EqualColumns: Layout {
  let spacing: CGFloat
  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    guard !subviews.isEmpty else { return .zero }
    let count = CGFloat(subviews.count)
    let gaps = spacing * (count - 1)
    let widest = subviews.map { $0.sizeThatFits(.unspecified).width }.max() ?? 0
    let width = proposal.width ?? widest * count + gaps
    let column = ProposedViewSize(width: max(0, (width - gaps) / count), height: nil)
    let height = subviews.map { $0.sizeThatFits(column).height }.max() ?? 0
    return CGSize(width: width, height: height)
  }
  func placeSubviews(
    in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
  ) {
    guard !subviews.isEmpty else { return }
    let count = CGFloat(subviews.count)
    let column = max(0, (bounds.width - spacing * (count - 1)) / count)
    for (index, subview) in subviews.enumerated() {
      subview.place(
        at: CGPoint(x: bounds.minX + CGFloat(index) * (column + spacing), y: bounds.minY),
        proposal: ProposedViewSize(width: column, height: bounds.height))
    }
  }
}

/// A place card's ground: the grouped rows' surface for the appearance (Dim and Paper have their
/// own), and on Explore the accent from the top-leading corner with a faint accent edge. The
/// list clips a row to its section's corners whatever the row draws (on a device a card of
/// `cardRadius` lost its edge at the corners, and the outer tiles had two kinds of corner), so
/// every card takes that shape from its container and matches the recent searches' card.
private struct SearchPlaceSurface: View {
  let lit: Bool
  @Environment(\.readingDisplay.groupedSurface) private var surface
  @Environment(\.readingDisplay.accent) private var accent
  @Environment(\.colorScheme) private var colorScheme
  var body: some View {
    let shape = ContainerRelativeShape()
    shape.fill(surface ?? Self.systemSurface)
      .overlay {
        if lit {
          let glow = SearchPlaceMetrics.glowOpacity
          shape.fill(
            EllipticalGradient(
              colors: [
                accent.opacity(colorScheme == .dark ? glow.dark : glow.light), accent.opacity(0),
              ],
              center: .topLeading, startRadiusFraction: 0, endRadiusFraction: 1))
          shape.strokeBorder(accent.opacity(SearchPlaceMetrics.edgeOpacity), lineWidth: 1)
        }
      }
  }
  /// The system's grouped cell colour, as the rows below have outside Dim and Paper.
  private static var systemSurface: Color {
    #if canImport(UIKit)
      Color(uiColor: .secondarySystemGroupedBackground)
    #else
      Color(nsColor: .controlBackgroundColor)
    #endif
  }
}

/// This device's recent searches for the account, newest first. Clearing sits by the heading as
/// a small action; one search goes by swiping or from its menu.
private struct RecentSearchesSection: View {
  let recent: [RecentSearch]
  let failed: Bool
  let retry: @MainActor () -> Void
  let choose: @MainActor (RecentSearch) -> Void
  let remove: @MainActor (RecentSearch) -> Void
  let clear: @MainActor () -> Void
  var body: some View {
    Section {
      if failed {
        StatusRow(
          tone: .failure, Text("Recent searches unavailable"),
          retry: RetryAction { retry() })
      }
      ForEach(recent) { entry in
        RecentSearchRow(entry: entry, choose: choose)
          .accessibilityIdentifier("recent-search-" + entry.id.uuidString)
          // One search can go without clearing the rest, as in reading history.
          .swipeActions {
            Button("Remove", role: .destructive) { remove(entry) }
          }
          .readingContextMenu {
            Button("Remove", systemImage: "trash", role: .destructive) { remove(entry) }
          }
      }
    } header: {
      HStack(alignment: .firstTextBaseline) {
        Text("Recent searches")
        Spacer(minLength: ReadingStyle.groupGap)
        if !recent.isEmpty {
          Button(action: clear) {
            Text("Clear").overhangingTarget(alignment: .trailing)
          }
          .buttonStyle(.borderless)
          .readingLinkTint()
          .textCase(nil)
          .accessibilityLabel(Text("Clear search history"))
          .accessibilityIdentifier("clear-search-history")
        }
      }
    }
  }
}

private struct RecentSearchRow: View {
  let entry: RecentSearch
  let choose: @MainActor (RecentSearch) -> Void
  var body: some View {
    Button {
      choose(entry)
    } label: {
      HStack(spacing: ReadingStyle.columnSpacing) {
        // The same symbol column as the suggestions', so titles start at one edge.
        Label {
          Text(entry.term).foregroundStyle(.primary)
        } icon: {
          Image(systemName: "clock").foregroundStyle(.secondary)
            .frame(width: ReadingStyle.smallAvatar)
        }
        Spacer(minLength: 0)
        Text(entry.filter.title).font(.caption).foregroundStyle(.secondary)
          .padding(.horizontal, MediaBadgeMetrics.horizontalPadding)
          .padding(.vertical, ReadingStyle.lineGap)
          .background(.fill.tertiary, in: Capsule())
      }
    }
    .foregroundStyle(.primary)
  }
}

extension SearchResultFilter {
  /// The result type's name, in the filter picker and beside a recent search.
  var title: LocalizedStringKey {
    switch self {
    case .top: "Top"
    case .latest: "Latest"
    case .people: "People"
    case .photos: "Photos"
    case .videos: "Videos"
    case .lists: "Lists"
    }
  }
}
