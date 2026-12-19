import Foundation
import Observation
import RoostAppleBridges
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostText
import SwiftUI

extension TimelinePostView {
  /// A timeline row and the focused post both carry their more menu in the header, so their
  /// action bars have the same columns. History versions and previews have no menu.
  var hasPostMenu: Bool { !previewOnly && !post.readOnlyHistory }
  /// Outside accessibility sizes the menu hangs over the author row's trailing end.
  var showsHeaderMenu: Bool { hasPostMenu && !dynamicType.isAccessibilitySize }
  static let headerMenuGlyph: CGFloat = PostRowMetrics.headerMenuGlyph
  /// The glyph sits at the trailing edge, on the name's line in a timeline row and centred on
  /// the avatar on the focused post; its target stays 44 pt.
  func headerPostMenu(_ translationSnapshot: PostTranslationSnapshot) -> some View {
    Menu {
      postMenuContent(translationSnapshot)
    } label: {
      Label("More post actions", systemImage: "ellipsis")
        .labelStyle(.iconOnly).font(.system(PostRowMetrics.headerMenuSymbolStyle))
        .frame(width: Self.headerMenuGlyph, height: Self.headerMenuGlyph, alignment: .trailing)
        .frame(
          width: PostRowMetrics.headerMenuHitSize,
          height: PostRowMetrics.headerMenuHitSize,
          alignment: expanded ? .trailing : .topTrailing
        )
        .contentShape(Rectangle())
    }.foregroundStyle(PostActionBar.iconColor)
      .accessibilityIdentifier(expanded ? "post-more-actions" : "feedback-menu")
  }
  var isOwnPost: Bool { post.author?.id.userID == post.owner.id.userID }
  @ViewBuilder func editHistoryButton(inline: Bool = false) -> some View {
    if editHistoryAvailable, !post.readOnlyHistory,
      let latest = post.editHistory?.versions.last, post.available
    {
      if inline {
        ReadingActionButton(
          title: String(localized: "Edit history"), image: "clock.arrow.circlepath",
          identifier: "post-edit-history", titleSize: typography.metadataSize
        ) { openRoute?.open(.editHistory(latest)) }
      } else {
        Button("Edit history", systemImage: "clock.arrow.circlepath") {
          openRoute?.open(.editHistory(latest))
        }.accessibilityIdentifier("post-edit-history")
      }
    }
  }
  func mediaZoomIdentity(_ media: Media) -> ReadingZoomIdentity? {
    guard let zoomScope, let entry, let child, let id = post.id else { return nil }
    return ReadingZoomIdentity(
      page: zoomScope.id, owner: post.owner, entry: entry, child: child, post: id,
      content: .media(media.id))
  }

  /// Time, views and the counts that open who reposted, quoted or liked, then the actions. The
  /// counts sit above the bar, apart from its targets, so a first like or repost never moves the
  /// bar under the finger. The bar has the same actions and symbols as a timeline row, its
  /// counted actions spread across the width before the bookmark; the more menu is in the
  /// header. The reply order follows the bar,
  /// and the row's one full-width hairline closes the post above the replies.
  var detailFooter: some View {
    VStack(alignment: .leading, spacing: 0) {
      detailMetadata
      PostActionBar(post: post, spreads: true)
    }
  }

  /// One line as on X: "9:55 PM · 12/17/2026 · 34K Views · 16 Reposts · 3 Quotes". When the
  /// counts do not fit beside the time they take a second line; accessibility sizes stack all.
  /// A line with counts is 44 pt tall, so their targets need no room of their own.
  @ViewBuilder var detailMetadata: some View {
    let counts = detailCounts
    let views = post.counts[.views].flatMap { $0 > 0 ? $0 : nil }
    let hasTimeLine = post.createdAt != nil || views != nil
    if hasTimeLine || !counts.isEmpty {
      Group {
        if dynamicType.isAccessibilitySize {
          VStack(alignment: .leading, spacing: 0) {
            timeAndViews(views).frame(minHeight: PostRowMetrics.headerMenuHitSize)
            ForEach(counts) { detailCountView($0) }
          }
        } else if counts.isEmpty || !hasTimeLine
          || detailMetadataFitsOneLine(views: views, counts: counts)
        {
          HStack(spacing: 4) {
            timeAndViews(views)
            ForEach(Array(counts.enumerated()), id: \.element.id) { index, count in
              if index > 0 || hasTimeLine { separatorDot }
              detailCountView(count)
            }
          }
          .frame(minHeight: PostRowMetrics.headerMenuHitSize)
        } else {
          VStack(alignment: .leading, spacing: 0) {
            // Over a line of 44 pt targets the time keeps the room it has on its own.
            timeAndViews(views).padding(.top, ReadingLayout(density).moduleSpacing)
            HStack(spacing: 4) {
              ForEach(Array(counts.enumerated()), id: \.element.id) { index, count in
                if index > 0 { separatorDot }
                detailCountView(count)
              }
            }
          }
        }
      }
      .font(typography.metadata).foregroundStyle(.secondary)
      .textSelection(.disabled)
    }
  }

  /// Whether the time, views and counts fit one line of the column, measured as they are drawn.
  func detailMetadataFitsOneLine(views: Int?, counts: [DetailCount]) -> Bool {
    let style = preferences?.countDisplay ?? .compact
    var segments: [(number: String?, text: String)] = []
    if let date = post.createdAt {
      segments.append((nil, ReadingDateFormat.timeAndDate(date, locale: locale)))
    }
    if let views {
      segments.append(
        (
          ReadingCountFormat.string(views, style: style, locale: locale),
          views == 1 ? String(localized: "View (count)") : String(localized: "Views (count)")
        ))
    }
    for count in counts {
      segments.append(
        (ReadingCountFormat.string(count.value, style: style, locale: locale), count.title))
    }
    // A couple of points spare for rounding, so a line that only just fits never truncates.
    return PostRowMetrics.metadataSegmentsWidth(segments, size: typography.metadataSize) + 2
      <= width
  }

  @ViewBuilder func timeAndViews(_ views: Int?) -> some View {
    if post.createdAt != nil || views != nil {
      HStack(spacing: 4) {
        if let date = post.createdAt { ReadingTimeAndDate(date: date) }
        if let views {
          if post.createdAt != nil { separatorDot }
          countLabel(
            views,
            title: views == 1
              ? String(localized: "View (count)") : String(localized: "Views (count)"))
        }
      }
    }
  }

  struct DetailCount: Identifiable {
    let id: String
    let value: Int
    let title: String
    let action: (() -> Void)?
  }

  /// The focused post's counts that open who quoted, reposted or (on the account's own post)
  /// liked it, so those lists are one tap away rather than in the menu. Quotes show even when
  /// their list can't open, since the action bar has no quote count.
  var detailCounts: [DetailCount] {
    guard let id = post.id else { return [] }
    var counts: [DetailCount] = []
    if let reposts = post.counts[.reposts], reposts > 0,
      postInteractionDirectories.contains(.reposts)
    {
      counts.append(
        DetailCount(
          id: "post-repost-count", value: reposts,
          title: reposts == 1
            ? String(localized: "Repost (count)") : String(localized: "Reposts")
        ) { openRoute?.open(.postInteractions(id, .reposts)) })
    }
    if let quotes = post.visibleQuoteCount {
      counts.append(
        DetailCount(
          id: "post-quote-count", value: quotes,
          title: quotes == 1 ? String(localized: "Quote (count)") : String(localized: "Quotes"),
          action: postInteractionDirectories.contains(.quotes)
            ? { openRoute?.open(.postInteractions(id, .quotes)) } : nil))
    }
    if isOwnPost, let likes = post.counts[.likes], likes > 0,
      postInteractionDirectories.contains(.likes)
    {
      counts.append(
        DetailCount(
          id: "post-like-count", value: likes,
          title: likes == 1 ? String(localized: "Like (count)") : String(localized: "Likes")
        ) { openRoute?.open(.postInteractions(id, .likes)) })
    }
    return counts
  }

  @ViewBuilder func detailCountView(_ count: DetailCount) -> some View {
    if let action = count.action {
      Button(action: action) {
        countLabel(count.value, title: count.title)
          .frame(minHeight: PostRowMetrics.headerMenuHitSize).contentShape(Rectangle())
      }.buttonStyle(.plain).accessibilityIdentifier(count.id)
    } else {
      countLabel(count.value, title: count.title)
    }
  }

  /// The number reads in the primary colour and the noun stays quiet, as on X. The detail shows
  /// one post, so a like or repost of it rolls its count as the action bar's does.
  func countLabel(_ value: Int, title: String) -> some View {
    HStack(spacing: PostRowMetrics.metadataCountSpacing) {
      ReadingCount(value: value).fontWeight(.semibold).foregroundStyle(.primary)
        .rollingCount(value)
      Text(verbatim: title)
    }
  }
  func resolveTranslationSnapshot() -> PostTranslationSnapshot {
    PostTranslationSnapshot.resolve(
      post: post, expanded: expanded, previewOnly: previewOnly,
      focalTranslation: focalTranslation, preferences: preferences,
      translationSettings: translationSettings, translation: translation)
  }

  func askedTranslationInput() -> PostTranslationInput {
    PostTranslationSnapshot.askedInput(
      post: post, expanded: expanded, previewOnly: previewOnly,
      focalTranslation: focalTranslation, preferences: preferences,
      translationSettings: translationSettings, translation: translation)
  }

  @ViewBuilder func bilingualTranslationBlock(_ translated: ReadingBody) -> some View {
    let size = expanded ? typography.detailSize : typography.bodySize
    HStack(alignment: .top, spacing: PostRowMetrics.bilingualBarSpacing) {
      Capsule().fill(.tertiary)
        .frame(width: PostRowMetrics.bilingualBarWidth)
      PostBodyTextView(
        text: translated.text,
        script: translated.script,
        width: PostRowMetrics.bilingualTextWidth(contentWidth: width),
        fontSize: size,
        lineHeight: display.lineHeight,
        selectable: expanded || post.readOnlyHistory,
        interactive: !previewOnly,
        accessibilityIdentifier: "post-bilingual-translation")
    }
    .padding(.top, PostRowMetrics.bilingualTopPadding)
  }

  func toggleTranslation() {
    guard !previewOnly else { return }
    translation.toggle(askedTranslationInput())
  }

  /// A row's translation control on its header line, when the line has room for it
  /// (`PostHeaderTranslation.fitsInHeader`, as the native cell's `PostRowLayout` decides); the
  /// focused post keeps its translation line, with its source and Copy translation.
  func headerTranslation(_ translationSnapshot: PostTranslationSnapshot)
    -> PostHeaderTranslation?
  {
    guard !expanded, post.author != nil,
      let control = PostHeaderTranslation.resolve(translationSnapshot, locale: locale),
      control.fitsInHeader(
        lineWidth: width, showsMenu: showsHeaderMenu, typography: typography,
        accessibilitySize: dynamicType.isAccessibilitySize)
    else { return nil }
    return control
  }
  func performHeaderTranslation(_ action: PostHeaderTranslation.Action) {
    guard !previewOnly else { return }
    switch action {
    case .toggle: toggleTranslation()
    case .retry: translation.retry(askedTranslationInput())
    case .settings: openRoute?.open(.setting(.translation))
    }
  }

  /// X's quiet link above the text it translates. Its 44 pt target takes up the spacing around
  /// it and overhangs the margins of the author row and the text, which keeps its taps there,
  /// so the link sits close to both; the states without a control keep the row's height.
  /// Accessibility sizes, whose line fills the target, take no overhang.
  func translationRow(_ translationSnapshot: PostTranslationSnapshot) -> some View {
    let overlap = PostRowMetrics.translationVerticalOverlap(
      density: density, isAccessibilitySize: dynamicType.isAccessibilitySize)
    return translationLine(translationSnapshot).font(typography.metadata)
      .frame(minHeight: PostRowMetrics.translationMinHeight, alignment: .leading)
      .padding(.vertical, -overlap)
  }
  static let translationOverhang: CGFloat = PostRowMetrics.translationOverhang
  /// Opening the edit history sits in one quiet row under the text; copying a translation sits
  /// on the translation's own line instead.
  @ViewBuilder var readingActions: some View {
    if canOpenEditHistory {
      editHistoryButton(inline: true).buttonStyle(.plain)
    }
  }
  var canOpenEditHistory: Bool {
    editHistoryAvailable && !post.readOnlyHistory && post.available
      && post.editHistory?.versions.last != nil
  }

  /// A shown translation names its source beside the link back to the original.
  @ViewBuilder func translationLine(_ translationSnapshot: PostTranslationSnapshot) -> some View {
    switch translationSnapshot.displayState {
    case .translating:
      Text("Translating…").foregroundStyle(.secondary)
    case .unavailable:
      Text(
        translationSnapshot.isUsingCloudTranslation
          ? "The selected translation service isn't available."
          : "X translation isn't available for this post right now."
      )
      .foregroundStyle(.secondary)
      .accessibilityIdentifier("post-translation-unavailable")
    case .failed:
      let reason = translationSnapshot.failureReason ?? .failed
      HStack(alignment: .firstTextBaseline, spacing: ReadingStyle.componentSpacing) {
        Text(translationErrorMessage(reason)).foregroundStyle(.secondary)
        if reason == .unauthorized || reason == .missingAPIKey {
          ReadingActionButton(
            title: String(localized: "Settings"), identifier: "post-translation-settings",
            titleSize: typography.metadataSize
          ) {
            openRoute?.open(.setting(.translation))
          }
        } else {
          ReadingActionButton(
            title: String(localized: "Retry"), identifier: "post-translation-retry",
            titleSize: typography.metadataSize
          ) {
            translation.retry(askedTranslationInput())
          }
        }
      }
      .accessibilityIdentifier("post-translation-failed")
    case .idle, .translated:
      if let result = translationSnapshot.shownTranslation {
        // The focused post copies its translation from the same line; when the three do not
        // fit, the copy link takes its own line below.
        let source = HStack(alignment: .firstTextBaseline, spacing: 4) {
          Text(Self.translatedBy(result, locale: locale)).foregroundStyle(.secondary)
            .accessibilityIdentifier("post-translation")
          separatorDot
          translationToggle(String(localized: "Show original"))
        }
        if let translated = translationSnapshot.copyableFocalTranslation {
          let sourceTitle = String(localized: Self.translatedBy(result, locale: locale))
          if !dynamicType.isAccessibilitySize,
            PostRowMetrics.metadataSegmentsWidth(
              [
                (nil, sourceTitle), (nil, String(localized: "Show original")),
                (nil, String(localized: "Copy translation")),
              ], size: typography.metadataSize) + 2 <= width
          {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
              source
              separatorDot
              copyTranslationButton(translated)
            }
          } else {
            VStack(alignment: .leading, spacing: 0) {
              source
              copyTranslationButton(translated)
            }
          }
        } else {
          source
        }
      } else if translationSnapshot.canTranslate {
        translationToggle(String(localized: "Show translation"))
      }
    }
  }
  var separatorDot: some View {
    Text(verbatim: "·").foregroundStyle(.secondary).accessibilityHidden(true)
  }
  func copyTranslationButton(_ translated: String) -> some View {
    ReadingActionButton(
      title: String(localized: "Copy translation"), identifier: "post-translation-copy",
      titleSize: typography.metadataSize
    ) {
      ReadingClipboard.copy(translated)
    }
    .buttonStyle(.plain)
  }
  func translationToggle(_ title: String) -> some View {
    ReadingActionButton(
      title: title, identifier: expanded ? "translate" : "preview-translate",
      titleSize: typography.metadataSize
    ) {
      toggleTranslation()
    }
  }

  /// Names the post's language when reported and indicates the actual provider that produced it.
  nonisolated static func translatedBy(_ result: RoostDomain.Translation, locale: Locale)
    -> LocalizedStringResource
  {
    let isX = result.provider == RoostDomain.Translation.xProvider
    let language = result.detectedSource.flatMap { locale.localizedString(forLanguageCode: $0) }
    if isX {
      if let language { return "Translated from \(language) by X" }
      return "Translated by X"
    }
    let provider = result.providerDisplayName ?? result.provider
    if let language { return "Translated from \(language) by \(provider)" }
    return "Translated by \(provider)"
  }

  /// Plain localized string equivalent of `translatedBy(_:locale:)` for native UIKit labels.
  nonisolated static func translatedByString(_ result: RoostDomain.Translation, locale: Locale)
    -> String
  {
    String(localized: translatedBy(result, locale: locale))
  }

  func articleMedia(_ media: Media) -> some View {
    PostMediaCell(
      media: media, post: post, images: images, environment: environment, columnWidth: width,
      aspectRatio: resolvedMediaRatio(media) ?? 1, maximumHeight: mediaMaximumHeight,
      zoomIdentity: mediaZoomIdentity(media), zoomScope: zoomScope,
      playbackContext: playbackContext, open: { openMedia(media, revealedMediaWarning) })
  }

  /// A landscape phone has about 440 pt of height; media keeps the post's text in view there.
  /// Compact media keeps more of a timeline in view; a focused post shows media full size.
  var compactMedia: Bool {
    PostMediaGeometry.isCompactMedia(mediaSize: mediaSize, expanded: expanded)
  }
  var carouselHeight: CGFloat {
    PostMediaGeometry.carouselHeight(
      verticalSizeClassCompact: verticalSizeClass == .compact, compactMedia: compactMedia)
  }
  var mediaMaximumHeight: CGFloat {
    PostMediaGeometry.maximumHeight(
      verticalSizeClassCompact: verticalSizeClass == .compact, compactMedia: compactMedia)
  }
  func resolvedMediaRatio(_ media: Media) -> CGFloat? {
    PostMediaCell.aspectRatio(of: media, owner: post.owner, mediaLayout: mediaLayout)
  }

  func carouselWidth(ratio: CGFloat) -> CGFloat {
    // The next item keeps a visible edge, so the row reads as one that scrolls.
    PostMediaGeometry.carouselItemWidth(
      columnWidth: width, carouselHeight: carouselHeight, itemRatio: ratio)
  }
  static let carouselPeek: CGFloat = PostMediaGeometry.carouselPeek

  @ViewBuilder var mediaGrid: some View {
    let spacing = ReadingLayout(density).columnSpacing
    if post.media.count > 1, !dynamicType.isAccessibilitySize {
      PostMediaCarousel(
        media: post.media,
        rowState: activeRowState,
        stateKey: postStateKey,
        spacing: spacing,
        aspectRatio: {
          PostMediaGeometry.carouselItemAspectRatio(resolvedRatio: resolvedMediaRatio($0))
        },
        itemWidth: { carouselWidth(ratio: $0) },
        cell: { media, ratio, isCurrent in
          mediaCell(
            media, aspectRatio: ratio,
            tileHeight: PostMediaGeometry.carouselItemHeight(
              columnWidth: width, carouselHeight: carouselHeight, itemRatio: ratio),
            isCarouselCurrent: isCurrent)
        }
      )
    } else {
      VStack(spacing: spacing) {
        ForEach(post.media) { mediaCell($0, aspectRatio: resolvedMediaRatio($0) ?? 1) }
      }
    }
  }

  func mediaCell(
    _ media: Media, aspectRatio: CGFloat, tileHeight: CGFloat? = nil,
    isCarouselCurrent: Bool = true
  ) -> some View {
    PostMediaCell(
      media: media, post: post, images: images, environment: environment, columnWidth: width,
      aspectRatio: aspectRatio, maximumHeight: mediaMaximumHeight, tileHeight: tileHeight,
      isCarouselCurrent: isCarouselCurrent, zoomIdentity: mediaZoomIdentity(media),
      zoomScope: zoomScope, playbackContext: playbackContext,
      open: { openMedia(media, revealedMediaWarning) })
  }

  var playbackContext: MediaPlaybackContext? {
    guard !previewOnly, let playbackResumeScope, let entry, let child, let id = post.id else {
      return nil
    }
    return playbackResumeScope.context(MediaPlaybackPlacement(entry: entry, child: child, post: id))
  }
}
