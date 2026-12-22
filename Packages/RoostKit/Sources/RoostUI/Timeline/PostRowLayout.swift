import CoreGraphics
import Foundation
import RoostDomain
import RoostIdentity
import RoostMedia
import SwiftUI

/// Complete, UIKit-view-independent layout geometry computed for one standard timeline post row.
/// Both the native cell (frame assignment + `preferredLayoutAttributesFitting`) and parity tests
/// consume this value directly.
nonisolated struct PostRowLayout {
  struct ActionMeasurement: Equatable, Sendable {
    let action: TimelinePostAction
    let size: CGSize
    let usesBoundedControl: Bool
  }

  struct QuoteLayout {
    let cardSize: CGSize
    let hasSideThumbnail: Bool
    let textColumnWidth: CGFloat
    let headerRect: CGRect?
    /// The translation control sits on the header line (`PostHeaderTranslation.fitsInHeader`);
    /// otherwise it keeps `translationRect`, a line of its own.
    let translationInHeader: Bool
    let translationRect: CGRect?
    let bodyRect: CGRect?
    let bodyLayout: PostTextLayout?
    let collapseButtonRect: CGRect?
    let bilingualBarRect: CGRect?
    let bilingualTextRect: CGRect?
    let bilingualLayout: PostTextLayout?
    let mediaWarningRect: CGRect?
    let mediaRect: CGRect?
  }

  let containerWidth: CGFloat
  let isRTL: Bool
  let readingColumnRect: CGRect
  let contentColumnLeadingX: CGFloat
  let contentWidth: CGFloat

  let pinnedRect: CGRect?
  let repostedByRect: CGRect?
  let avatarRect: CGRect?
  let deletingRect: CGRect?

  let headerRowRect: CGRect?
  let headerMenuRect: CGRect?
  let replyingToRect: CGRect?
  /// As `QuoteLayout.translationInHeader`, for the post's own header.
  let translationInHeader: Bool
  let translationLayoutRect: CGRect?
  let translationHitRect: CGRect?
  let bodyRect: CGRect?
  let bodyLayout: PostTextLayout?
  let collapseButtonRect: CGRect?
  let bilingualBarRect: CGRect?
  let bilingualTextRect: CGRect?
  let bilingualLayout: PostTextLayout?
  let cardRect: CGRect?
  let mediaRect: CGRect?
  let mediaItemSizes: [CGSize]
  let quoteRect: CGRect?
  let quoteLayout: QuoteLayout?
  let actionBarLayoutRect: CGRect?
  let actionBarFrame: CGRect?
  let actionItemFrames: [CGRect]
  let actionBarOverflowsHorizontally: Bool
  let actionBarContentWidth: CGFloat
  let bookmarkRemovedRect: CGRect?
  let dividerRect: CGRect
  let totalHeight: CGFloat
}

/// Input snapshot describing every visual and layout factor for computing a `PostRowLayout`.
nonisolated struct PostRowLayoutInput {
  let post: PostRowModel
  let containerWidth: CGFloat
  let displayScale: CGFloat
  let isRTL: Bool
  let density: ReadingDensity
  let typography: ReadingTypography
  let lineHeight: ReadingLineHeight
  let mediaSize: MediaSize
  let verticalSizeClassCompact: Bool
  let showAuthorHandle: Bool
  let showVerificationBadge: Bool
  /// Whether the "Replying to @x" line shows (see `TimelineConversationLayout.showsReplyingTo`).
  let showsReplyingTo: Bool
  let countDisplay: CountDisplay
  let isPinned: Bool
  let isDeleting: Bool
  let hasPostMenu: Bool
  let showFullText: Bool
  let collapseLongPosts: Bool
  let postLineLimit: Int
  let showMoreTitle: String
  let shownBody: ReadingBody?
  let hasTranslationControls: Bool
  /// The control the header line would show (`PostHeaderTranslation`).
  let headerTranslation: PostHeaderTranslation?
  let translationLineHeight: CGFloat?
  let bilingualBody: ReadingBody?
  let mediaWarningMasked: Bool
  let mediaAllowed: Bool
  let mediaWarningHeight: CGFloat?
  let mediaAspectRatios: [CGFloat?]
  let quoteShownBody: ReadingBody?
  let quoteHasTranslationControls: Bool
  let quoteHeaderTranslation: PostHeaderTranslation?
  let quoteTranslationHasAction: Bool
  let quoteBilingualBody: ReadingBody?
  let quoteShowFullText: Bool
  let quoteMediaAllowed: Bool
  let quoteMediaWarningMasked: Bool
  let cardHeight: CGFloat?
  let actionMeasurements: [PostRowLayout.ActionMeasurement]
  let bookmarkRemovedVisible: Bool
}

nonisolated enum PostRowLayoutCalculator {
  @MainActor
  static func compute(
    _ input: PostRowLayoutInput,
    textCache: PostTextLayoutCache = .shared
  ) -> PostRowLayout {
    compute(input) { attributed, width, fontSize, lineSpacing, lineLimit, rtl, tailMetrics in
      textCache.layout(
        attributed: attributed,
        width: width,
        fontSize: fontSize,
        lineSpacing: lineSpacing,
        lineLimit: lineLimit,
        defaultRightToLeft: rtl,
        tailMetrics: tailMetrics)
    }
  }

  static func compute(
    _ input: PostRowLayoutInput,
    resolveTextLayout: (
      _ attributed: AttributedString,
      _ width: CGFloat,
      _ fontSize: CGFloat,
      _ lineSpacing: CGFloat,
      _ lineLimit: Int?,
      _ defaultRightToLeft: Bool,
      _ tailMetrics: PostBodyTail.Metrics?
    ) -> PostTextLayout
  ) -> PostRowLayout {
    let readingLayout = ReadingLayout(input.density)
    let containerW = max(1, input.containerWidth.isFinite ? input.containerWidth : 320)
    let scale = max(1, input.displayScale)
    let colW = PostRowMetrics.readingColumnWidth(containerWidth: containerW)
    let colX = PostRowMetrics.readingColumnOriginX(containerWidth: containerW)
    let innerX = colX + ReadingStyle.pageInset
    let innerW = PostRowMetrics.innerWidth(containerWidth: containerW)
    let hasAvatar = input.post.available && input.post.author != nil
    let gutter = PostRowMetrics.avatarGutterWidth(
      hasAvatarColumn: hasAvatar, density: input.density)
    let contentLeadingX = innerX + gutter
    let contentW = max(1, innerW - gutter)

    func snap(_ value: CGFloat) -> CGFloat {
      PostRowMetrics.pixelCeil(value, displayScale: scale)
    }

    func rect(leadingX: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat) -> CGRect {
      PostRowMetrics.mirroredRect(
        leadingX: leadingX, y: y, width: width, height: height,
        containerWidth: containerW, isRTL: input.isRTL)
    }

    // 1. Social context lines ("Pinned", "Name reposted"), as `PostSocialContextLabel` lays
    // them out: the symbol in the avatar column, a 32 pt target hanging into the margins.
    var postY = readingLayout.rowTop
    func socialContextRect() -> CGRect {
      let metaH = snap(
        PostRowFontMetrics.systemLineHeight(size: input.typography.metadataSize, weight: .medium))
      let h = max(PostRowMetrics.socialContextMinHeight, metaH)
      let overhang = PostRowMetrics.socialContextOverhang(density: input.density)
      let line = rect(leadingX: innerX, y: postY - overhang.top, width: innerW, height: h)
      postY += h - overhang.top - overhang.bottom + readingLayout.componentSpacing
      return line
    }
    let pinnedRect = input.isPinned ? socialContextRect() : nil
    let repostedByRect = input.post.repostedBy != nil ? socialContextRect() : nil

    // 2. Avatar column
    let avatarRect: CGRect? =
      hasAvatar
      ? rect(
        leadingX: innerX, y: postY, width: ReadingStyle.avatar, height: ReadingStyle.avatar)
      : nil

    // 3. Content column VStack (spacing = componentSpacing)
    var contentY = postY
    var hasContentItem = false
    func advanceContent() {
      if hasContentItem { contentY += readingLayout.componentSpacing }
      hasContentItem = true
    }

    // 3a. Author header row + trailing menu overlay
    var headerRowRect: CGRect?
    var headerMenuRect: CGRect?
    if input.post.author != nil {
      advanceContent()
      // "Name ✓ @handle · 2h" is one line: the name's line sets its height.
      let headerH = snap(
        PostRowFontMetrics.systemLineHeight(size: input.typography.nameSize, weight: .semibold))
      headerRowRect = rect(
        leadingX: contentLeadingX, y: contentY, width: contentW, height: headerH)
      if input.hasPostMenu {
        let menuSize = PostRowMetrics.headerMenuHitSize
        headerMenuRect = rect(
          leadingX: contentLeadingX + contentW - menuSize + PostRowMetrics.headerMenuOverhang,
          y: contentY,
          width: menuSize, height: menuSize)
      }
      contentY += headerH
    } else if input.hasPostMenu {
      advanceContent()
      let menuSize = PostRowMetrics.headerMenuHitSize
      headerRowRect = rect(
        leadingX: contentLeadingX, y: contentY, width: contentW, height: menuSize)
      headerMenuRect = rect(
        leadingX: contentLeadingX + contentW - menuSize + PostRowMetrics.headerMenuOverhang,
        y: contentY,
        width: menuSize, height: menuSize)
      contentY += menuSize
    }

    // 3b. "Replying to @handle"
    var replyingToRect: CGRect?
    if input.showsReplyingTo {
      advanceContent()
      let h = snap(PostRowFontMetrics.systemLineHeight(size: input.typography.metadataSize))
      replyingToRect = rect(leadingX: contentLeadingX, y: contentY, width: contentW, height: h)
      contentY += h
    }

    // 3c. Translation: on the header line when it fits there, else a row of its own (with
    // SwiftUI-matching negative vertical padding).
    let translationInHeader =
      input.post.author != nil
      && input.headerTranslation?.fitsInHeader(
        lineWidth: contentW, showsMenu: input.hasPostMenu, typography: input.typography) == true
    var translationLayoutRect: CGRect?
    var translationHitRect: CGRect?
    if input.hasTranslationControls, !translationInHeader {
      advanceContent()
      let overlap = PostRowMetrics.translationVerticalOverlap(
        density: input.density, isAccessibilitySize: false)
      let rawH = max(
        PostRowMetrics.translationMinHeight,
        input.translationLineHeight
          ?? snap(PostRowFontMetrics.systemLineHeight(size: input.typography.metadataSize))
      )
      let netH = max(0, rawH - 2 * overlap)
      translationLayoutRect = rect(
        leadingX: contentLeadingX, y: contentY, width: contentW, height: netH)
      translationHitRect = rect(
        leadingX: contentLeadingX, y: contentY - overlap, width: contentW, height: rawH)
      contentY += netH
    }

    // 3d. Body text + optional collapse button
    var bodyRect: CGRect?
    var bodyLayout: PostTextLayout?
    var collapseButtonRect: CGRect?
    let postBodyLayoutRule = PostBodyLayout(
      collapse: input.collapseLongPosts,
      lines: input.postLineLimit,
      expanded: false,
      history: false,
      accessibility: false)
    if let shown = input.shownBody {
      advanceContent()
      let fontSize = input.typography.bodySize
      let spacing = CGFloat(
        input.lineHeight.spacing(size: Double(fontSize), cjk: shown.script.cjk))
      let limit = postBodyLayoutRule.lineLimit(revealed: input.showFullText)
      let tailMetrics: PostBodyTail.Metrics? =
        limit != nil
        ? PostBodyTail.Metrics(
          link: PostRowFontMetrics.singleLineWidth(input.showMoreTitle, size: fontSize),
          ellipsis: PostRowFontMetrics.singleLineWidth(PostBodyTail.mark, size: fontSize),
          gap: (fontSize / 4).rounded())
        : nil
      let resolved = resolveTextLayout(
        shown.text, contentW, fontSize, spacing, limit, shown.script.rightToLeft, tailMetrics)
      bodyLayout = resolved
      bodyRect = rect(
        leadingX: contentLeadingX, y: contentY, width: contentW, height: resolved.height)
      contentY += resolved.height

      if postBodyLayoutRule.canCollapse, input.showFullText,
        resolved.lines.count > postBodyLayoutRule.lines
      {
        // Matches SwiftUI ReadingActionButton.padding(.top, -layout.componentSpacing):
        // VStack adds componentSpacing, then negative top padding cancels it exactly.
        let buttonH = PostActionBarGeometry.boundedMinimumDimension
        collapseButtonRect = rect(
          leadingX: contentLeadingX, y: contentY, width: contentW, height: buttonH)
        contentY += buttonH
      }
    }

    // 3e. Bilingual translation block
    var bilingualBarRect: CGRect?
    var bilingualTextRect: CGRect?
    var bilingualLayout: PostTextLayout?
    if let bilingual = input.bilingualBody {
      advanceContent()
      let topPad = PostRowMetrics.bilingualTopPadding
      let bWidth = PostRowMetrics.bilingualTextWidth(contentWidth: contentW)
      let fontSize = input.typography.bodySize
      let spacing = CGFloat(
        input.lineHeight.spacing(size: Double(fontSize), cjk: bilingual.script.cjk))
      let resolved = resolveTextLayout(
        bilingual.text, bWidth, fontSize, spacing, nil, bilingual.script.rightToLeft, nil)
      bilingualLayout = resolved
      let barY = contentY + topPad
      bilingualBarRect = rect(
        leadingX: contentLeadingX, y: barY,
        width: PostRowMetrics.bilingualBarWidth, height: resolved.height)
      bilingualTextRect = rect(
        leadingX: contentLeadingX + PostRowMetrics.bilingualBarWidth
          + PostRowMetrics.bilingualBarSpacing,
        y: barY, width: bWidth, height: resolved.height)
      contentY += topPad + resolved.height
    }

    // 3f. Link card
    var cardRect: CGRect?
    if let cardH = input.cardHeight, cardH > 0 {
      advanceContent()
      cardRect = rect(leadingX: contentLeadingX, y: contentY, width: contentW, height: cardH)
      contentY += cardH
    }

    // 3g. Media section
    var mediaRect: CGRect?
    var mediaItemSizes: [CGSize] = []
    if !input.post.media.isEmpty {
      if input.mediaWarningMasked {
        advanceContent()
        let maskH = input.mediaWarningHeight ?? 110
        mediaRect = rect(leadingX: contentLeadingX, y: contentY, width: contentW, height: maskH)
        contentY += maskH
      } else if input.mediaAllowed {
        advanceContent()
        let compactMedia = PostMediaGeometry.isCompactMedia(
          mediaSize: input.mediaSize, expanded: false)
        if input.post.media.count == 1 {
          let ratio = input.mediaAspectRatios.first.flatMap { $0 } ?? 1
          let maxH = PostMediaGeometry.maximumHeight(
            verticalSizeClassCompact: input.verticalSizeClassCompact, compactMedia: compactMedia)
          let size = PostMediaGeometry.tileSize(
            width: contentW, aspectRatio: ratio, maximumHeight: maxH)
          mediaItemSizes = [size]
          mediaRect = rect(
            leadingX: contentLeadingX, y: contentY, width: contentW, height: size.height)
          contentY += size.height
        } else {
          let carouselH = PostMediaGeometry.carouselHeight(
            verticalSizeClassCompact: input.verticalSizeClassCompact, compactMedia: compactMedia)
          var maxH: CGFloat = 0
          for idx in input.post.media.indices {
            let resolvedRatio =
              idx < input.mediaAspectRatios.count ? input.mediaAspectRatios[idx] : nil
            let itemRatio = PostMediaGeometry.carouselItemAspectRatio(resolvedRatio: resolvedRatio)
            let itemW = PostMediaGeometry.carouselItemWidth(
              columnWidth: contentW, carouselHeight: carouselH, itemRatio: itemRatio)
            let itemH = PostMediaGeometry.carouselItemHeight(
              columnWidth: contentW, carouselHeight: carouselH, itemRatio: itemRatio)
            mediaItemSizes.append(CGSize(width: itemW, height: itemH))
            maxH = max(maxH, itemH)
          }
          mediaRect = rect(leadingX: contentLeadingX, y: contentY, width: contentW, height: maxH)
          contentY += maxH
        }
      }
    }

    // 3h. Quote card
    var quoteRect: CGRect?
    var quoteLayout: PostRowLayout.QuoteLayout?
    if let quote = input.post.quote {
      advanceContent()
      let qLayout = computeQuoteLayout(
        quote: quote,
        availableWidth: contentW,
        input: input,
        scale: scale,
        resolveTextLayout: resolveTextLayout)
      quoteLayout = qLayout
      quoteRect = rect(
        leadingX: contentLeadingX, y: contentY, width: contentW, height: qLayout.cardSize.height)
      contentY += qLayout.cardSize.height
    }

    // 3i. Action bar (with SwiftUI-matching negative top/bottom padding)
    var actionBarLayoutRect: CGRect?
    var actionBarFrame: CGRect?
    var actionItemFrames: [CGRect] = []
    var actionBarOverflows = false
    var actionBarContentWidth: CGFloat = contentW
    if !input.actionMeasurements.isEmpty {
      advanceContent()
      let sizes = input.actionMeasurements.map(\.size)
      let barResult = PostActionBarGeometry.itemFrames(
        sizes: sizes,
        trailing: input.actionMeasurements.map { PostActionBarGeometry.trails($0.action) },
        pitch: PostActionBarGeometry.pitch(metadataSize: input.typography.metadataSize),
        availableWidth: contentW,
        countDisplay: input.countDisplay,
        isRTL: input.isRTL)
      let topOverlap = PostRowMetrics.actionBarTopOverlap(density: input.density)
      let bottomOverlap = PostRowMetrics.actionBarBottomOverlap(density: input.density)
      let rawBarH = barResult.totalHeight
      let netBarH = max(0, rawBarH - topOverlap - bottomOverlap)
      actionBarLayoutRect = rect(
        leadingX: contentLeadingX, y: contentY, width: contentW, height: netBarH)
      actionBarFrame = rect(
        leadingX: contentLeadingX, y: contentY - topOverlap, width: contentW, height: rawBarH)
      actionItemFrames = barResult.frames
      actionBarOverflows = barResult.overflowsHorizontally
      actionBarContentWidth = barResult.contentWidth
      contentY += netBarH
    }

    // A spinner (20 pt) beside "Deleting…" at the metadata step, in the actions' place: they
    // cannot be used meanwhile, and the row keeps its height. Only a row without actions adds
    // it as a last line.
    var deletingRect: CGRect?
    if input.isDeleting {
      let h = max(
        20, snap(PostRowFontMetrics.systemLineHeight(size: input.typography.metadataSize)))
      if let bar = actionBarLayoutRect {
        deletingRect = CGRect(x: bar.minX, y: bar.midY - h / 2, width: bar.width, height: h)
      } else {
        advanceContent()
        deletingRect = rect(leadingX: contentLeadingX, y: contentY, width: contentW, height: h)
        contentY += h
      }
    }

    let hStackBottom = max(avatarRect?.maxY ?? postY, contentY)
    var finalY = hStackBottom

    // 4. Optional Bookmarks removal notice (sibling in outer VStack with spacing = moduleSpacing)
    var bookmarkRemovedRect: CGRect?
    if input.bookmarkRemovedVisible {
      finalY += readingLayout.moduleSpacing
      let h = snap(PostRowFontMetrics.systemLineHeight(size: input.typography.metadataSize))
      bookmarkRemovedRect = rect(leadingX: innerX, y: finalY, width: innerW, height: h)
      finalY += h
    }

    finalY += readingLayout.rowBottom
    let dividerH = PostRowMetrics.dividerHeight(displayScale: scale)
    let dividerRect = CGRect(x: colX, y: finalY, width: colW, height: dividerH)
    let totalHeight = PostRowMetrics.pixelCeil(finalY + dividerH, displayScale: scale)

    return PostRowLayout(
      containerWidth: containerW,
      isRTL: input.isRTL,
      readingColumnRect: CGRect(x: colX, y: 0, width: colW, height: totalHeight),
      contentColumnLeadingX: contentLeadingX,
      contentWidth: contentW,
      pinnedRect: pinnedRect,
      repostedByRect: repostedByRect,
      avatarRect: avatarRect,
      deletingRect: deletingRect,
      headerRowRect: headerRowRect,
      headerMenuRect: headerMenuRect,
      replyingToRect: replyingToRect,
      translationInHeader: translationInHeader,
      translationLayoutRect: translationLayoutRect,
      translationHitRect: translationHitRect,
      bodyRect: bodyRect,
      bodyLayout: bodyLayout,
      collapseButtonRect: collapseButtonRect,
      bilingualBarRect: bilingualBarRect,
      bilingualTextRect: bilingualTextRect,
      bilingualLayout: bilingualLayout,
      cardRect: cardRect,
      mediaRect: mediaRect,
      mediaItemSizes: mediaItemSizes,
      quoteRect: quoteRect,
      quoteLayout: quoteLayout,
      actionBarLayoutRect: actionBarLayoutRect,
      actionBarFrame: actionBarFrame,
      actionItemFrames: actionItemFrames,
      actionBarOverflowsHorizontally: actionBarOverflows,
      actionBarContentWidth: actionBarContentWidth,
      bookmarkRemovedRect: bookmarkRemovedRect,
      dividerRect: dividerRect,
      totalHeight: totalHeight)
  }

  private static func computeQuoteLayout(
    quote: QuoteRowModel,
    availableWidth: CGFloat,
    input: PostRowLayoutInput,
    scale: CGFloat,
    resolveTextLayout: (
      _ attributed: AttributedString,
      _ width: CGFloat,
      _ fontSize: CGFloat,
      _ lineSpacing: CGFloat,
      _ lineLimit: Int?,
      _ defaultRightToLeft: Bool,
      _ tailMetrics: PostBodyTail.Metrics?
    ) -> PostTextLayout
  ) -> PostRowLayout.QuoteLayout {
    let inset = ReadingStyle.cardInset
    let bodyKind = TimelinePostView.quoteBody(available: quote.available, text: quote.text)
    let hasText = bodyKind == .text
    let previewMedia = quote.available && input.quoteMediaAllowed ? quote.media.first : nil
    let hasSideThumbnail = previewMedia != nil && hasText
    let textColW = PostQuoteGeometry.estimatedTextWidth(
      availableWidth: availableWidth, hasSideThumbnail: hasSideThumbnail)
    let innerW = max(1, availableWidth - 2 * inset)

    func snap(_ value: CGFloat) -> CGFloat {
      PostRowMetrics.pixelCeil(value, displayScale: scale)
    }

    func localRect(leadingX: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat) -> CGRect {
      PostRowMetrics.mirroredRect(
        leadingX: leadingX, y: y, width: width, height: height,
        containerWidth: availableWidth, isRTL: input.isRTL)
    }

    var y = inset
    var hasTextColumnContent = false
    func advanceTextColumn() {
      if hasTextColumnContent { y += ReadingLayout(input.density).componentSpacing }
      hasTextColumnContent = true
    }

    let nameH = snap(
      PostRowFontMetrics.systemLineHeight(size: input.typography.nameSize, weight: .semibold))
    let hasQuoteAvatar = quote.available && (quote.author != nil || quote.authorAvatar != nil)
    let hasHeader =
      hasQuoteAvatar || quote.author != nil || quote.username != nil || quote.createdAt != nil
    var headerRect: CGRect?
    if hasHeader {
      advanceTextColumn()
      let headerH = max(hasQuoteAvatar ? PostQuoteGeometry.avatar : 0, nameH)
      headerRect = localRect(leadingX: inset, y: y, width: textColW, height: headerH)
      y += headerH
    }

    let headerLineWidth =
      textColW - (hasQuoteAvatar ? PostQuoteGeometry.avatar + PostQuoteGeometry.headerSpacing : 0)
    let translationInHeader =
      hasHeader && quote.author != nil
      && input.quoteHeaderTranslation?.fitsInHeader(
        lineWidth: headerLineWidth, showsMenu: false, typography: input.typography) == true
    var translationRect: CGRect?
    var bodyRect: CGRect?
    var bodyLayout: PostTextLayout?
    var collapseButtonRect: CGRect?
    var bilingualBarRect: CGRect?
    var bilingualTextRect: CGRect?
    var bilingualLayout: PostTextLayout?
    var mediaWarningRect: CGRect?

    if bodyKind == .unavailable {
      advanceTextColumn()
      let h = snap(PostRowFontMetrics.systemLineHeight(size: input.typography.nameSize))
      bodyRect = localRect(leadingX: inset, y: y, width: textColW, height: h)
      y += h
    } else if hasText, let displayed = input.quoteShownBody {
      if input.quoteHasTranslationControls, !translationInHeader {
        advanceTextColumn()
        let captionH = snap(PostRowFontMetrics.systemLineHeight(size: input.typography.captionSize))
        let tH = PostQuoteGeometry.translationRowHeight(
          hasAction: input.quoteTranslationHasAction, captionHeight: captionH)
        translationRect = localRect(leadingX: inset, y: y, width: textColW, height: tH)
        y += tH
      }
      advanceTextColumn()
      let size = input.typography.nameSize
      let spacing = CGFloat(
        input.lineHeight.spacing(size: Double(size), cjk: displayed.script.cjk))
      let quoteRule = QuoteBodyLayout(previewOnly: false, history: false, accessibility: false)
      let limit = quoteRule.lineLimit(revealed: input.quoteShowFullText)
      let tailMetrics: PostBodyTail.Metrics? =
        limit != nil
        ? PostBodyTail.Metrics(
          link: PostRowFontMetrics.singleLineWidth(input.showMoreTitle, size: size),
          ellipsis: PostRowFontMetrics.singleLineWidth(PostBodyTail.mark, size: size),
          gap: (size / 4).rounded())
        : nil
      let resolved = resolveTextLayout(
        displayed.text, textColW, size, spacing, limit, displayed.script.rightToLeft, tailMetrics)
      bodyLayout = resolved
      bodyRect = localRect(leadingX: inset, y: y, width: textColW, height: resolved.height)
      y += resolved.height

      if quoteRule.canToggleInPlace, input.quoteShowFullText,
        resolved.lines.count > QuoteBodyLayout.defaultLineLimit
      {
        let btnH = PostActionBarGeometry.boundedMinimumDimension
        collapseButtonRect = localRect(leadingX: inset, y: y, width: textColW, height: btnH)
        y += btnH
      }

      if let bilingual = input.quoteBilingualBody {
        advanceTextColumn()
        y += PostQuoteGeometry.bilingualTopPadding
        let bW = PostQuoteGeometry.bilingualTextWidth(quoteTextWidth: textColW)
        let bSpacing = CGFloat(
          input.lineHeight.spacing(size: Double(size), cjk: bilingual.script.cjk))
        let bLayout = resolveTextLayout(
          bilingual.text, bW, size, bSpacing, nil, bilingual.script.rightToLeft, nil)
        bilingualLayout = bLayout
        bilingualBarRect = localRect(
          leadingX: inset, y: y, width: PostQuoteGeometry.bilingualBarWidth, height: bLayout.height)
        bilingualTextRect = localRect(
          leadingX: inset + PostQuoteGeometry.bilingualBarWidth
            + PostQuoteGeometry.bilingualBarSpacing,
          y: y, width: bW, height: bLayout.height)
        y += bLayout.height
      }
    }

    if quote.available, input.quoteMediaWarningMasked, !quote.media.isEmpty {
      advanceTextColumn()
      let h = snap(PostRowFontMetrics.systemLineHeight(size: input.typography.metadataSize))
      mediaWarningRect = localRect(leadingX: inset, y: y, width: textColW, height: h)
      y += h
    }

    var mediaRect: CGRect?
    if previewMedia != nil {
      if hasSideThumbnail {
        let thumb = PostQuoteGeometry.thumbnail
        mediaRect = localRect(
          leadingX: availableWidth - inset - thumb, y: inset, width: thumb, height: thumb)
        y = max(y, inset + thumb)
      } else {
        if hasTextColumnContent { y += ReadingLayout(input.density).columnSpacing }
        let mediaH = PostQuoteGeometry.fullWidthMediaHeight(availableWidth: availableWidth)
        mediaRect = localRect(leadingX: inset, y: y, width: innerW, height: mediaH)
        y += mediaH
      }
    }

    let rawContentH = max(0, y - inset)
    let contentH = max(PostQuoteGeometry.minHeight, rawContentH)
    let centerDY = contentH > rawContentH ? (contentH - rawContentH) / 2 : 0
    func shifted(_ r: CGRect?) -> CGRect? {
      guard let r, centerDY > 0 else { return r }
      return r.offsetBy(dx: 0, dy: centerDY)
    }
    let totalCardH = contentH + 2 * inset
    return PostRowLayout.QuoteLayout(
      cardSize: CGSize(width: availableWidth, height: totalCardH),
      hasSideThumbnail: hasSideThumbnail,
      textColumnWidth: textColW,
      headerRect: shifted(headerRect),
      translationInHeader: translationInHeader,
      translationRect: shifted(translationRect),
      bodyRect: shifted(bodyRect),
      bodyLayout: bodyLayout,
      collapseButtonRect: shifted(collapseButtonRect),
      bilingualBarRect: shifted(bilingualBarRect),
      bilingualTextRect: shifted(bilingualTextRect),
      bilingualLayout: bilingualLayout,
      mediaWarningRect: shifted(mediaWarningRect),
      mediaRect: shifted(mediaRect))
  }
}
