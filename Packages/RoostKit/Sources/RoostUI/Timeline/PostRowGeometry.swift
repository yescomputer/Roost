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
  static let headerMenuGlyph: CGFloat = 20
  static let headerMenuGap: CGFloat = 6
  static let headerMenuHitSize = ReadingStyle.minimumTap
  static let headerNameBadgeSpacing: CGFloat = 4
  static let repostedByMinHeight: CGFloat = 32
  static let translationMinHeight = PostActionBarGeometry.boundedMinimumDimension
  static let translationOverhang: CGFloat = 6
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

  static func repostedByLeadingOffset(density: ReadingDensity, isAccessibilitySize: Bool)
    -> CGFloat
  {
    isAccessibilitySize ? 0 : ReadingStyle.avatar + ReadingLayout(density).columnSpacing
  }

  static let footnoteCountSpacing: CGFloat = 3
  static let footnoteSeparatorSpacing: CGFloat = 4

  /// The width of footnote segments ("12K Views") joined by spaced dots, as the focused post's
  /// time line draws them, with each number semibold.
  @MainActor static func footnoteSegmentsWidth(
    _ segments: [(number: String?, text: String)], dynamicType: DynamicTypeSize
  ) -> CGFloat {
    #if canImport(UIKit)
      let size = UIFont.preferredFont(
        forTextStyle: .footnote,
        compatibleWith: UITraitCollection(
          preferredContentSizeCategory: UIContentSizeCategory(dynamicType))
      ).pointSize
      let regular = UIFont.systemFont(ofSize: size)
      let semibold = UIFont.systemFont(ofSize: size, weight: .semibold)
    #else
      let size = NSFont.preferredFont(forTextStyle: .footnote).pointSize
      let regular = NSFont.systemFont(ofSize: size)
      let semibold = NSFont.systemFont(ofSize: size, weight: .semibold)
    #endif
    func measure(_ text: String, _ font: Any) -> CGFloat {
      ceil((text as NSString).size(withAttributes: [.font: font]).width)
    }
    let separator = measure("·", regular) + 2 * footnoteSeparatorSpacing
    var total: CGFloat = 0
    for (index, segment) in segments.enumerated() {
      if index > 0 { total += separator }
      if let number = segment.number {
        total += measure(number, semibold) + footnoteCountSpacing
      }
      total += measure(segment.text, regular)
    }
    return total
  }

  /// How far the reposted-by row's 32 pt target hangs into the row's top margin and the
  /// spacing below it, so the row sets only about its line's height.
  static func repostedByOverhang(density: ReadingDensity) -> (top: CGFloat, bottom: CGFloat) {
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
  static let headerSpacing: CGFloat = 6
  static let textColumnSpacing: CGFloat = 5
  static let bilingualBarWidth: CGFloat = 2.5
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

/// Shared action-bar column and spread formulas used by both SwiftUI `PostActionBarLayout` and the
/// native UIKit action bar.
nonisolated enum PostActionBarGeometry {
  static let minimumGap: CGFloat = 8
  static let fallbackHorizontalSpacing: CGFloat = 12
  static let fallbackVerticalSpacing: CGFloat = 4
  /// SwiftUI rounds both edges of a representable to screen pixels. A native control keeps one
  /// point over the minimum, so rounding a row that starts between pixels still leaves at least
  /// 44 pt of native bounds.
  static let boundedMinimumDimension = ReadingStyle.minimumTap + 1
  static let swiftUIMinimumDimension = ReadingStyle.minimumTap
  static let iconTitleGap: CGFloat = 4
  /// Every action's symbol, native or SwiftUI, reply to share, is drawn at the body text style.
  static let iconStyle = Font.TextStyle.body
  #if canImport(UIKit)
    static let iconUIStyle = UIFont.TextStyle.body
  #endif

  /// Evenly spaced column starts, or `nil` when an action would reach the next column.
  static func columns(_ widths: [CGFloat], width: CGFloat, last: CGFloat) -> [CGFloat]? {
    let count = widths.count
    guard count > 1 else { return widths.isEmpty ? [] : [0] }
    let step = max(0, width - max(last, widths[count - 1])) / CGFloat(count - 1)
    var xs = (0..<count - 1).map { step * CGFloat($0) }
    xs.append(width - widths[count - 1])
    for index in 0..<count - 1 where xs[index] + widths[index] + minimumGap > xs[index + 1] {
      return nil
    }
    return xs
  }

  /// Actions spread from edge to edge with equal gaps between them.
  static func spread(_ widths: [CGFloat], width: CGFloat) -> [CGFloat] {
    let count = widths.count
    guard count > 1 else { return widths.isEmpty ? [] : [0] }
    let gap = max(minimumGap, (width - widths.reduce(0, +)) / CGFloat(count - 1))
    var x: CGFloat = 0
    return widths.map { itemWidth in
      defer { x += itemWidth + gap }
      return x
    }
  }

  /// Resolves item frames within a bar of `availableWidth`, handling both horizontal column/spread
  /// layout and `.full` vertical-stack fallback / `.compact` horizontal-scroll overflow.
  static func itemFrames(
    sizes: [CGSize],
    availableWidth: CGFloat,
    lastWidthHint: CGFloat = 0,
    countDisplay: CountDisplay = .compact,
    isRTL: Bool = false
  ) -> (frames: [CGRect], totalHeight: CGFloat, overflowsHorizontally: Bool, contentWidth: CGFloat)
  {
    guard !sizes.isEmpty else { return ([], 0, false, 0) }
    let widths = sizes.map(\.width)
    let naturalWidth =
      widths.reduce(0, +) + minimumGap * CGFloat(max(0, sizes.count - 1))
    let rowHeight = sizes.reduce(CGFloat.zero) { max($0, $1.height) }

    if availableWidth >= naturalWidth {
      let last = max(lastWidthHint, widths.last ?? 0)
      let xs =
        columns(widths, width: availableWidth, last: last)
        ?? spread(widths, width: availableWidth)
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

  static func textStyleLineHeight(
    style: TextStyleKind, dynamicType: DynamicTypeSize = .large
  ) -> CGFloat {
    #if canImport(UIKit)
      let uiStyle: UIFont.TextStyle =
        switch style {
        case .caption: .caption1
        case .footnote: .footnote
        case .subheadline: .subheadline
        case .callout: .callout
        case .headline: .headline
        }
      let category = UIContentSizeCategory(dynamicType)
      let traits = UITraitCollection(preferredContentSizeCategory: category)
      return UIFont.preferredFont(forTextStyle: uiStyle, compatibleWith: traits).lineHeight
    #elseif canImport(AppKit)
      let baseSize: CGFloat =
        switch style {
        case .caption: 12
        case .footnote: 13
        case .subheadline: 15
        case .callout: 16
        case .headline: 17
        }
      let weight: Font.Weight = style == .headline ? .semibold : .regular
      return systemLineHeight(size: baseSize, weight: weight)
    #endif
  }

  static func systemAscender(size: CGFloat, weight: Font.Weight = .regular) -> CGFloat {
    #if canImport(UIKit)
      let uiWeight: UIFont.Weight =
        switch weight {
        case .semibold: .semibold
        case .bold: .bold
        case .medium: .medium
        default: .regular
        }
      return UIFont.systemFont(ofSize: size, weight: uiWeight).ascender
    #elseif canImport(AppKit)
      let nsWeight: NSFont.Weight =
        switch weight {
        case .semibold: .semibold
        case .bold: .bold
        case .medium: .medium
        default: .regular
        }
      return NSFont.systemFont(ofSize: size, weight: nsWeight).ascender
    #endif
  }

  static func textStyleAscender(
    style: TextStyleKind, dynamicType: DynamicTypeSize = .large
  ) -> CGFloat {
    #if canImport(UIKit)
      let uiStyle: UIFont.TextStyle =
        switch style {
        case .caption: .caption1
        case .footnote: .footnote
        case .subheadline: .subheadline
        case .callout: .callout
        case .headline: .headline
        }
      let category = UIContentSizeCategory(dynamicType)
      let traits = UITraitCollection(preferredContentSizeCategory: category)
      return UIFont.preferredFont(forTextStyle: uiStyle, compatibleWith: traits).ascender
    #elseif canImport(AppKit)
      let baseSize: CGFloat =
        switch style {
        case .caption: 12
        case .footnote: 13
        case .subheadline: 15
        case .callout: 16
        case .headline: 17
        }
      let weight: Font.Weight = style == .headline ? .semibold : .regular
      return systemAscender(size: baseSize, weight: weight)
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

  static func monospacedCountWidth(_ text: String, dynamicType: DynamicTypeSize = .large)
    -> CGFloat
  {
    #if canImport(UIKit)
      let base = UIFont.preferredFont(
        forTextStyle: .footnote,
        compatibleWith: UITraitCollection(preferredContentSizeCategory: .large))
      let descriptor = base.fontDescriptor.addingAttributes([
        .featureSettings: [
          [
            UIFontDescriptor.FeatureKey.type: kNumberSpacingType,
            UIFontDescriptor.FeatureKey.selector: kMonospacedNumbersSelector,
          ]
        ]
      ])
      let traits = UITraitCollection(
        preferredContentSizeCategory: UIContentSizeCategory(dynamicType))
      let font = UIFontMetrics(forTextStyle: .footnote).scaledFont(
        for: UIFont(descriptor: descriptor, size: base.pointSize), compatibleWith: traits)
      return ceil((text as NSString).size(withAttributes: [.font: font]).width)
    #elseif canImport(AppKit)
      let font = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular)
      return ceil((text as NSString).size(withAttributes: [.font: font]).width)
    #endif
  }

  nonisolated enum TextStyleKind: Sendable {
    case caption, footnote, subheadline, callout, headline
  }
}
