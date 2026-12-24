import CoreGraphics
import Foundation
import RoostDomain
import RoostIdentity
import RoostLinks
import RoostMedia
import SwiftUI

#if canImport(UIKit)
  import UIKit
#elseif canImport(AppKit)
  import AppKit
#endif

/// Single UIKit-free source of truth for timeline post row spacing, column widths, overlaps, and
/// sub-component geometry, shared by both SwiftUI views (`TimelineRowView` / `TimelinePostView` /
/// `TimelineQuoteCard` / `MediaPreviewTile` / `PostCardView` / `PostActionBar`) and the native
/// `UICollectionViewCell` implementation.
nonisolated enum PostRowMetrics {
  /// The header's "…" sits centred in a `headerMenuGlyph` square at the top trailing corner of
  /// its 44 pt target (on the name's line), at this text style, in SwiftUI and UIKit alike.
  static let headerMenuGlyph: CGFloat = 20
  static let headerMenuSymbolStyle = Font.TextStyle.subheadline
  #if canImport(UIKit)
    static let headerMenuSymbolUIStyle = UIFont.TextStyle.subheadline
  #endif
  static let headerMenuGap: CGFloat = 6
  static let headerMenuHitSize = ReadingStyle.minimumTap
  /// How far the menu's target reaches past the column into the page margin, so that it starts
  /// where the header line's reservation does: the translation control at the line's end and the
  /// menu never share a point.
  static let headerMenuOverhang =
    min(headerMenuHitSize - headerMenuGlyph - headerMenuGap, ReadingStyle.pageInset)
  static let headerNameBadgeSpacing: CGFloat = 4
  /// A conversation's thread line in the avatar column.
  static let connectorWidth: CGFloat = 2
  /// A social context line ("Pinned", "Name reposted") is a 32 pt target, short of 44 so a
  /// near miss above the author opens the post rather than the reposter.
  static let socialContextMinHeight: CGFloat = 32
  static let translationMinHeight = PostActionBarGeometry.boundedMinimumDimension
  static let translationOverhang: CGFloat = 6
  /// The bar beside a bilingual translation, in a post and a quoted post alike; its ends are
  /// round (half its width).
  static let bilingualBarWidth: CGFloat = 3
  static let bilingualBarSpacing: CGFloat = 8
  static let bilingualTopPadding: CGFloat = 2
  static let actionBarDefaultHeight = PostActionBarGeometry.boundedMinimumDimension
  static let actionBarSwiftUIHeight = ReadingStyle.minimumTap
  static let fallbackContentWidth: CGFloat = 320

  static func readingColumnWidth(containerWidth: CGFloat) -> CGFloat {
    let clamped =
      containerWidth.isFinite && containerWidth > 0 ? containerWidth : fallbackContentWidth
    return min(clamped, ReadingStyle.readingWidth)
  }

  static func readingColumnOriginX(containerWidth: CGFloat) -> CGFloat {
    let clamped =
      containerWidth.isFinite && containerWidth > 0 ? containerWidth : fallbackContentWidth
    return max(0, (clamped - readingColumnWidth(containerWidth: clamped)) / 2)
  }

  static func innerWidth(containerWidth: CGFloat) -> CGFloat {
    max(1, readingColumnWidth(containerWidth: containerWidth) - 2 * ReadingStyle.pageInset)
  }

  static func avatarGutterWidth(hasAvatarColumn: Bool, density: ReadingDensity) -> CGFloat {
    hasAvatarColumn ? ReadingStyle.avatar + ReadingLayout(density).columnSpacing : 0
  }

  static func contentWidth(
    containerWidth: CGFloat?,
    hasAvatarColumn: Bool,
    density: ReadingDensity,
    previewOnly: Bool = false
  ) -> CGFloat {
    guard !previewOnly, let containerWidth, containerWidth.isFinite, containerWidth > 0 else {
      return fallbackContentWidth
    }
    let inner = innerWidth(containerWidth: containerWidth)
    return max(1, inner - avatarGutterWidth(hasAvatarColumn: hasAvatarColumn, density: density))
  }

  static let metadataCountSpacing: CGFloat = 3
  static let metadataSeparatorSpacing = ReadingStyle.inlineGap

  /// The width of metadata segments ("12K Views") at the post's metadata size, joined by spaced
  /// dots as the focused post's time line draws them, with each number semibold.
  static func metadataSegmentsWidth(
    _ segments: [(number: String?, text: String)], size: CGFloat
  ) -> CGFloat {
    let separator =
      PostRowFontMetrics.singleLineWidth("·", size: size) + 2 * metadataSeparatorSpacing
    var total: CGFloat = 0
    for (index, segment) in segments.enumerated() {
      if index > 0 { total += separator }
      if let number = segment.number {
        total +=
          PostRowFontMetrics.singleLineWidth(number, size: size, weight: .semibold)
          + metadataCountSpacing
      }
      total += PostRowFontMetrics.singleLineWidth(segment.text, size: size)
    }
    return total
  }

  /// How far a social context line's 32 pt target hangs into the row's top margin and the
  /// spacing below it, so the line sets only about its text's height.
  static func socialContextOverhang(density: ReadingDensity) -> (top: CGFloat, bottom: CGFloat) {
    let layout = ReadingLayout(density)
    return (min(layout.rowTop, 8), min(layout.componentSpacing, 6))
  }

  static func headerMenuTrailingReservation(showsHeaderMenu: Bool) -> CGFloat {
    showsHeaderMenu ? headerMenuGlyph + headerMenuGap : 0
  }

  static func translationVerticalOverlap(density: ReadingDensity, isAccessibilitySize: Bool)
    -> CGFloat
  {
    let overhang: CGFloat = isAccessibilitySize ? 0 : translationOverhang
    return ReadingLayout(density).componentSpacing + overhang
  }

  static func bilingualTextWidth(contentWidth: CGFloat) -> CGFloat {
    max(1, contentWidth - bilingualBarWidth - bilingualBarSpacing)
  }

  static func actionBarTopOverlap(density: ReadingDensity) -> CGFloat {
    ReadingLayout(density).componentSpacing
  }

  static func actionBarBottomOverlap(density: ReadingDensity) -> CGFloat {
    min(ReadingLayout(density).rowBottom, 6)
  }

  static func dividerHeight(displayScale: CGFloat) -> CGFloat {
    1.0 / max(1, displayScale)
  }

  static func pixelRound(_ value: CGFloat, displayScale: CGFloat) -> CGFloat {
    let scale = max(1, displayScale)
    return (value * scale).rounded() / scale
  }

  static func pixelCeil(_ value: CGFloat, displayScale: CGFloat) -> CGFloat {
    let scale = max(1, displayScale)
    return ceil(value * scale) / scale
  }

  static func mirroredRect(
    leadingX: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat, containerWidth: CGFloat,
    isRTL: Bool
  ) -> CGRect {
    let x = isRTL ? (containerWidth - leadingX - width) : leadingX
    return CGRect(x: x, y: y, width: width, height: height)
  }
}

/// Shared media aspect-ratio, height-cap, and carousel-width formulas used by both SwiftUI and
/// native UIKit media layouts.
nonisolated enum PostMediaGeometry {
  static let carouselPeek: CGFloat = 24
  static let compactMaximumHeight: CGFloat = 220
  static let landscapeCarouselHeight: CGFloat = 220
  static let compactCarouselHeight: CGFloat = 160
  static let standardCarouselHeight: CGFloat = 300

  static func isCompactMedia(mediaSize: MediaSize, expanded: Bool) -> Bool {
    mediaSize == .compact && !expanded
  }

  static func maximumHeight(verticalSizeClassCompact: Bool, compactMedia: Bool) -> CGFloat {
    verticalSizeClassCompact || compactMedia
      ? compactMaximumHeight : ReadingStyle.mediaMaximumHeight
  }

  static func carouselHeight(verticalSizeClassCompact: Bool, compactMedia: Bool) -> CGFloat {
    verticalSizeClassCompact
      ? landscapeCarouselHeight
      : compactMedia ? compactCarouselHeight : standardCarouselHeight
  }

  static func carouselItemAspectRatio(resolvedRatio: CGFloat?) -> CGFloat {
    (resolvedRatio ?? 0) > 1 ? 1.2 : 2.0 / 3.0
  }

  static func carouselItemWidth(
    columnWidth: CGFloat, carouselHeight: CGFloat, itemRatio: CGFloat
  ) -> CGFloat {
    min(max(1, columnWidth - carouselPeek), carouselHeight * itemRatio)
  }

  static func carouselItemHeight(
    columnWidth: CGFloat, carouselHeight: CGFloat, itemRatio: CGFloat
  ) -> CGFloat {
    let ratio = itemRatio.isFinite && itemRatio > 0 ? itemRatio : 1
    return carouselItemWidth(
      columnWidth: columnWidth, carouselHeight: carouselHeight, itemRatio: ratio) / ratio
  }

  /// The carousel item at rest at `offset`. `snaps` are the offsets the items can rest at, clamped
  /// to the scrollable range: the last items may share one, and then `current` stays.
  static func carouselSettledIndex(snaps: [CGFloat], offset: CGFloat, current: Int) -> Int {
    guard let nearest = snaps.indices.min(by: { abs(snaps[$0] - offset) < abs(snaps[$1] - offset) })
    else { return 0 }
    return snaps.indices.contains(current) && abs(snaps[current] - snaps[nearest]) <= 1
      ? current : nearest
  }

  /// The item one swipe away. Going back passes over items that rest where `current` does, so
  /// the swipe always moves the carousel.
  static func carouselTargetIndex(snaps: [CGFloat], current: Int, step: Int) -> Int {
    guard step < 0, snaps.indices.contains(current) else {
      return max(0, min(snaps.count - 1, current + step))
    }
    return snaps[..<current].lastIndex { abs($0 - snaps[current]) > 1 } ?? 0
  }

  static func tileSize(width: CGFloat, aspectRatio: CGFloat, maximumHeight: CGFloat?) -> CGSize {
    let safeWidth = width.isFinite ? max(0, width) : PostRowMetrics.fallbackContentWidth
    let ratio = aspectRatio.isFinite && aspectRatio > 0 ? aspectRatio : 1
    let maxH = maximumHeight ?? .infinity
    return CGSize(width: safeWidth, height: min(safeWidth / ratio, maxH))
  }
}

/// Shared quote card geometry formulas used by both `TimelineQuoteCard` and the native quote view.
nonisolated enum PostQuoteGeometry {
  static let avatar: CGFloat = 20
  static let thumbnail: CGFloat = 72
  static let sideThumbnailSpacing: CGFloat = 10
  static let mediaHeight: CGFloat = 160
  static let minHeight: CGFloat = 44
  /// Between the small avatar and the author line.
  static let headerSpacing: CGFloat = 6
  static let bilingualBarWidth = PostRowMetrics.bilingualBarWidth
  static let bilingualBarSpacing: CGFloat = 6
  static let bilingualTopPadding: CGFloat = 2
  static let translationMinHeight: CGFloat = 36

  static func estimatedTextWidth(availableWidth: CGFloat, hasSideThumbnail: Bool) -> CGFloat {
    let inner = availableWidth - 2 * ReadingStyle.cardInset
    let deduction = hasSideThumbnail ? thumbnail + sideThumbnailSpacing : 0
    return max(1, inner - deduction)
  }

  static func bilingualTextWidth(quoteTextWidth: CGFloat) -> CGFloat {
    max(1, quoteTextWidth - bilingualBarWidth - bilingualBarSpacing)
  }

  static func fullWidthMediaHeight(availableWidth: CGFloat) -> CGFloat {
    min(mediaHeight, max(1, availableWidth - 2 * ReadingStyle.cardInset) * 9 / 16)
  }

  static func translationRowHeight(hasAction: Bool, captionHeight: CGFloat) -> CGFloat {
    let floor =
      hasAction ? PostActionBarGeometry.boundedMinimumDimension : translationMinHeight
    return max(floor, captionHeight)
  }
}

/// Shared link card geometry formulas used by both `PostCardView` and native link cards.
nonisolated enum PostCardGeometry {
  static let coverHeights: ClosedRange<CGFloat> = 100...260
  static let thumbnailSize: CGFloat = 72
  static let summarySpacing: CGFloat = 10
  /// Between a card's site and its title.
  static let headlineSpacing: CGFloat = 2
  static let minHeight: CGFloat = 44
  static let defaultAspect: CGFloat = 1.91

  /// Revalidates a link card's URL and checks whether it has enough information to show a card.
  static func visibleLinkURL(_ card: PostCard) -> URL? {
    guard let url = SafeTextURL.parse(card.url.absoluteString) else { return nil }
    let informative: Bool =
      if case .unknown = card.kind { false } else { true }
    guard
      informative || url.host?.lowercased() != "t.co" || card.title?.isEmpty == false
        || card.summary?.isEmpty == false
    else { return nil }
    return url
  }

  /// The site a card names: its display domain, else the link's host (often `t.co`).
  static func displayHost(_ card: PostCard, url: URL) -> String {
    card.domain ?? url.host ?? url.absoluteString
  }

  /// Resolves the rendered card kind (large-image cards step down to summary when sharing a post
  /// with a quote card).
  static func shownKind(card: PostCard, compact: Bool) -> PostCard.Kind {
    compact && card.kind == .summaryLargeImage ? .summary : card.kind
  }

  static func resolvedAspect(image: PostCard.Image, lockedAspect: CGFloat?) -> CGFloat {
    if let width = image.width, let height = image.height, width > 0, height > 0 {
      return CGFloat(width) / CGFloat(height)
    }
    if let lockedAspect, lockedAspect > 0 {
      return lockedAspect
    }
    return defaultAspect
  }

  static func coverFills(aspect: CGFloat, width: CGFloat) -> Bool {
    guard aspect > 0, width > 0 else { return true }
    let natural = width / aspect
    return natural >= coverHeights.lowerBound * 0.95 && natural <= coverHeights.upperBound * 1.05
  }

  static func coverHeight(aspect: CGFloat, availableWidth: CGFloat) -> CGFloat {
    min(
      coverHeights.upperBound,
      max(coverHeights.lowerBound, availableWidth / max(0.5, aspect)))
  }
}

/// Shared action-bar geometry used by both SwiftUI `PostActionBarLayout` and the native UIKit
/// action bar: symbol size and weight, the counted actions' pitch and the item positions.
nonisolated enum PostActionBarGeometry {
  static let minimumGap: CGFloat = 8
  /// Five counted actions of a widely read post close up to this before a count is shortened.
  static let tightGap: CGFloat = 4
  static let fallbackHorizontalSpacing: CGFloat = 12
  static let fallbackVerticalSpacing: CGFloat = 4
  /// SwiftUI rounds both edges of a representable to screen pixels. A native control keeps one
  /// point over the minimum, so rounding a row that starts between pixels still leaves at least
  /// 44 pt of native bounds.
  static let boundedMinimumDimension = ReadingStyle.minimumTap + 1
  static let swiftUIMinimumDimension = ReadingStyle.minimumTap
  static let iconTitleGap: CGFloat = 4
  /// Action symbols sit beside the counts at about their size, in a light weight: the bar reads
  /// as quiet metadata under the post, not as a row of buttons. A selection is heavier or
  /// filled as well as coloured.
  static func iconSize(metadataSize: CGFloat) -> CGFloat { (metadataSize * 1.15).rounded() }
  static let iconWeight = Font.Weight.light
  static let selectedIconWeight = Font.Weight.semibold
  #if canImport(UIKit)
    static func symbolConfiguration(metadataSize: CGFloat, selected: Bool = false)
      -> UIImage.SymbolConfiguration
    {
      UIImage.SymbolConfiguration(
        font: .systemFont(
          ofSize: iconSize(metadataSize: metadataSize), weight: selected ? .semibold : .light))
    }
  #endif
  /// The step between counted actions' starts (reply, repost, like, views): fixed, so the bar
  /// does not stretch with the row's width and a column lines up from row to row.
  static func pitch(metadataSize: CGFloat) -> CGFloat { (metadataSize * 4.6).rounded() }
  /// The focused post's step: its row is the page's own, with nothing to line up with, so the
  /// actions share the whole width instead of keeping the timeline's columns.
  static func spreadPitch(count: Int, width: CGFloat) -> CGFloat {
    width / CGFloat(max(1, count))
  }

  /// Bookmark and share end the row at its trailing edge; the others start at its leading edge,
  /// in the reader's order within each group.
  static func trails(_ action: TimelinePostAction) -> Bool {
    action == .bookmark || action == .share
  }
  /// A counted action's symbol starts its target, bookmark's included, so a first count does not
  /// move the symbol under the finger. Share has no count and ends on the row's edge.
  static func alignment(_ action: TimelinePostAction) -> PostActionAlignment {
    action == .share ? .trailing : .leading
  }

  /// Leading x of each action: counted actions on columns `pitch` apart (a count wider than its
  /// column pushes the next one along rather than overlapping it), the others packed against
  /// the trailing edge. A row too narrow for that pitch narrows it, then the gaps; nil when the
  /// actions do not fit at their natural widths at all.
  static func positions(
    _ widths: [CGFloat], trailing: [Bool], width: CGFloat, pitch: CGFloat
  ) -> [CGFloat]? {
    positions(widths, trailing: trailing, width: width, pitch: pitch, gap: minimumGap)
      ?? positions(widths, trailing: trailing, width: width, pitch: pitch, gap: tightGap)
  }
  private static func positions(
    _ widths: [CGFloat], trailing: [Bool], width: CGFloat, pitch: CGFloat, gap: CGFloat
  ) -> [CGFloat]? {
    guard !widths.isEmpty else { return [] }
    var xs = [CGFloat](repeating: 0, count: widths.count)
    var cursor = width
    for index in widths.indices.reversed() where trailing[index] {
      cursor -= widths[index]
      xs[index] = cursor
    }
    let leading = widths.indices.filter { !trailing[$0] }
    let room = leading.count < widths.count ? cursor - gap : width
    func place(_ step: CGFloat) -> CGFloat {
      var end: CGFloat = -gap
      for (column, index) in leading.enumerated() {
        let x = max(step * CGFloat(column), end + gap)
        xs[index] = x
        end = x + widths[index]
      }
      return end
    }
    guard cursor >= 0 else { return nil }
    if place(pitch) <= room { return xs }
    if leading.count > 1, let last = leading.last {
      let step = (room - widths[last]) / CGFloat(leading.count - 1)
      if place(max(0, step)) <= room { return xs }
    }
    return place(0) <= room ? xs : nil
  }

  /// Resolves item frames within a bar of `availableWidth`, handling both horizontal column/spread
  /// layout and `.full` vertical-stack fallback / `.compact` horizontal-scroll overflow.
  static func itemFrames(
    sizes: [CGSize],
    trailing: [Bool],
    pitch: CGFloat,
    availableWidth: CGFloat,
    countDisplay: CountDisplay = .compact,
    isRTL: Bool = false
  ) -> (frames: [CGRect], totalHeight: CGFloat, overflowsHorizontally: Bool, contentWidth: CGFloat)
  {
    guard !sizes.isEmpty else { return ([], 0, false, 0) }
    let widths = sizes.map(\.width)
    let rowHeight = sizes.reduce(CGFloat.zero) { max($0, $1.height) }

    if let xs = positions(widths, trailing: trailing, width: availableWidth, pitch: pitch) {
      let frames: [CGRect] = zip(xs, sizes).map { x, size in
        let y = (rowHeight - size.height) / 2
        return PostRowMetrics.mirroredRect(
          leadingX: x, y: y, width: size.width, height: size.height,
          containerWidth: availableWidth, isRTL: isRTL)
      }
      return (frames, rowHeight, false, availableWidth)
    }

    if countDisplay == .full {
      var y: CGFloat = 0
      var frames: [CGRect] = []
      frames.reserveCapacity(sizes.count)
      for (idx, size) in sizes.enumerated() {
        if idx > 0 { y += fallbackVerticalSpacing }
        frames.append(
          PostRowMetrics.mirroredRect(
            leadingX: 0, y: y, width: size.width, height: size.height,
            containerWidth: availableWidth, isRTL: isRTL))
        y += size.height
      }
      return (frames, y, false, availableWidth)
    } else {
      var x: CGFloat = 0
      var frames: [CGRect] = []
      frames.reserveCapacity(sizes.count)
      for (idx, size) in sizes.enumerated() {
        if idx > 0 { x += fallbackHorizontalSpacing }
        let y = (rowHeight - size.height) / 2
        frames.append(CGRect(x: x, y: y, width: size.width, height: size.height))
        x += size.width
      }
      return (frames, rowHeight, true, x)
    }
  }
}

/// Cross-platform single-line font metric lookup used by `PostRowLayout` so macOS host tests and
/// iOS UIKit layout produce consistent heights without depending on UIKit views.
nonisolated enum PostRowFontMetrics {
  static func systemLineHeight(size: CGFloat, weight: Font.Weight = .regular) -> CGFloat {
    #if canImport(UIKit)
      let uiWeight: UIFont.Weight =
        switch weight {
        case .semibold: .semibold
        case .bold: .bold
        case .medium: .medium
        default: .regular
        }
      return UIFont.systemFont(ofSize: size, weight: uiWeight).lineHeight
    #elseif canImport(AppKit)
      let nsWeight: NSFont.Weight =
        switch weight {
        case .semibold: .semibold
        case .bold: .bold
        case .medium: .medium
        default: .regular
        }
      let font = NSFont.systemFont(ofSize: size, weight: nsWeight)
      return ceil(font.ascender - font.descender + font.leading)
    #endif
  }

  static func singleLineWidth(_ text: String, size: CGFloat, weight: Font.Weight = .regular)
    -> CGFloat
  {
    #if canImport(UIKit)
      let uiWeight: UIFont.Weight =
        switch weight {
        case .semibold: .semibold
        case .bold: .bold
        case .medium: .medium
        default: .regular
        }
      let font = UIFont.systemFont(ofSize: size, weight: uiWeight)
      return ceil((text as NSString).size(withAttributes: [.font: font]).width)
    #elseif canImport(AppKit)
      let nsWeight: NSFont.Weight =
        switch weight {
        case .semibold: .semibold
        case .bold: .bold
        case .medium: .medium
        default: .regular
        }
      let font = NSFont.systemFont(ofSize: size, weight: nsWeight)
      return ceil((text as NSString).size(withAttributes: [.font: font]).width)
    #endif
  }
}
