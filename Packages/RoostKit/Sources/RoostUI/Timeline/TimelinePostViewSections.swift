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
    ReadingMenu {
      postMenuContent(translationSnapshot)
    } label: {
      Label("More post actions", systemImage: "ellipsis")
        .labelStyle(.iconOnly).font(.system(PostRowMetrics.headerMenuSymbolStyle))
        .frame(width: Self.headerMenuGlyph, height: Self.headerMenuGlyph, alignment: .trailing)
        .padding(.trailing, PostRowMetrics.headerMenuOverhang)
        .frame(
          width: PostRowMetrics.headerMenuHitSize,
          height: PostRowMetrics.headerMenuHitSize,
          alignment: expanded ? .trailing : .topTrailing
        )
        .contentShape(Rectangle())
    }.foregroundStyle(PostActionBar.iconColor)
      // The target reaches into the page margin; the glyph stays on the column's edge.
      .padding(.trailing, -PostRowMetrics.headerMenuOverhang)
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

  /// Time and views, then the counts of reposts, quotes, likes and bookmarks on a line of their
  /// own, then the actions as symbols alone spread across the width: every count is said once,
  /// apart from the targets, so a first like or repost never moves the bar under the finger. The
  /// more menu is in the header; the reply order follows the bar, and the row's one full-width
  /// hairline closes the post above the replies.
  var detailFooter: some View {
    VStack(alignment: .leading, spacing: 0) {
      let stats = focalStats
      let hasTime = post.createdAt != nil || detailViews != nil
      detailMetadata(hasStats: !stats.isEmpty)
      if !stats.isEmpty {
        // The counts' 44 pt line reaches up behind the time, which takes no taps, so the two
        // read as one block and the footer grows by about one line of metadata.
        FocalPostStatsLine(stats: stats) { directory in
          if let id = post.id { openRoute?.open(.postInteractions(id, directory)) }
        }
        .padding(
          .top,
          hasTime && !dynamicType.isAccessibilitySize
            ? -ReadingLayout(density).componentSpacing : 0)
      }
      PostActionBar(post: post, focal: true)
    }
  }

  /// "9:55 PM · 12/17/2026 · 34K Views" (`timeAndViews`). Over the bar's targets
  /// alone the line is a target tall, as the line of counts is when it follows instead; above
  /// the counts it keeps the room it has on its own.
  @ViewBuilder func detailMetadata(hasStats: Bool) -> some View {
    let views = detailViews
    if post.createdAt != nil || views != nil {
      timeAndViews(views)
        .font(typography.metadata).foregroundStyle(.secondary)
        .textSelection(.disabled)
        .padding(.top, hasStats ? ReadingLayout(density).columnSpacing : 0)
        .frame(
          minHeight: hasStats ? nil : PostRowMetrics.headerMenuHitSize, alignment: .leading)
    }
  }

  var detailViews: Int? { post.counts[.views].flatMap { $0 > 0 ? $0 : nil } }

  /// Accessibility sizes give the time and the views a line each.
  @ViewBuilder func timeAndViews(_ views: Int?) -> some View {
    if post.createdAt != nil || views != nil {
      let layout =
        dynamicType.isAccessibilitySize
        ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0))
        : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 4))
      layout {
        if let date = post.createdAt { ReadingTimeAndDate(date: date) }
        if let views {
          if post.createdAt != nil, !dynamicType.isAccessibilitySize { separatorDot }
          countLabel(
            views,
            title: views == 1
              ? String(localized: "View (count)") : String(localized: "Views (count)"))
        }
      }
    }
  }

  /// The focused post's counts as they stand, a like or repost waiting for X included, so the
  /// line rolls with the reader's own change as the bar's counts did.
  var focalStats: [FocalPostStat] {
    guard post.id != nil else { return [] }
    func live(_ action: PostAction) -> Int? {
      interactions?.count(action, of: post) ?? post.counts[action.count]
    }
    return FocalPostStat.resolve(
      counts: [
        .reposts: live(.repost), .quotes: post.visibleQuoteCount, .likes: live(.like),
        .bookmarks: live(.bookmark),
      ].compactMapValues { $0 },
      isOwnPost: isOwnPost, directories: postInteractionDirectories)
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
