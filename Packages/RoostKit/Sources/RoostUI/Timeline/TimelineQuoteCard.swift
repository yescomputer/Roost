import Foundation
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostText
import SwiftUI

/// Renders a quoted post card inside a timeline or detail post with its own independent in-place
/// expand/collapse state. Tapping the card opens the quoted post; inline links and the expand
/// control keep their own hit regions without activating the card or the outer post.
struct TimelineQuoteCard: View {
  let quote: QuoteRowModel
  let owner: AccountRef
  let images: any ImageLoading
  let environment: MediaEnvironment
  let availableWidth: CGFloat
  let previewOnly: Bool
  let history: Bool
  /// Shows the row's own quote translation without driving it (`TimelinePostView.mirrorsRow`).
  var allowsAutomatic = true
  var reply = false
  var mirrorsRow = false
  var rowStateItem: TimelineRowStateKey.Item? = nil
  let openQuote: (PostIdentity) -> Void

  @Environment(\.readingDisplay) private var display
  @Environment(\.readingServices) private var services
  @Environment(\.postContext.rowState) private var rowState
  @Environment(\.openRoute) private var openRoute
  @Environment(\.locale) private var locale
  @Environment(\.dynamicTypeSize) private var dynamicType
  @Environment(\.displayScale) private var scale
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  @State private var localShowingFullText = false
  @State private var quoteTranslationBox = LazyStateBox<PostTranslationModel>()
  private var activeRowState: TimelineRowStateStore? {
    previewOnly || history ? nil : rowState
  }
  private var quoteStateKey: TimelineRowStateKey? {
    rowStateItem.map { TimelineRowStateKey(item: $0, placement: .quote(quote.id)) }
  }
  private var showingFullText: Bool {
    if let activeRowState, let quoteStateKey {
      return activeRowState.isTextExpanded(for: quoteStateKey)
    }
    return localShowingFullText
  }
  private func setShowingFullText(_ expanded: Bool) {
    if let activeRowState, let quoteStateKey {
      activeRowState.setTextExpanded(expanded, for: quoteStateKey)
    } else {
      localShowingFullText = expanded
    }
  }
  private var mirroredTranslation: PostTranslationModel? {
    guard mirrorsRow, let rowState, let quoteStateKey else { return nil }
    return rowState.existingTranslation(for: quoteStateKey)
  }
  private var quoteTranslation: PostTranslationModel {
    if let mirroredTranslation { return mirroredTranslation }
    if let activeRowState, let quoteStateKey {
      return activeRowState.translation(for: quoteStateKey)
    }
    return quoteTranslationBox.value
  }

  static let sideThumbnailSpacing: CGFloat = PostQuoteGeometry.sideThumbnailSpacing
  /// The longest-edge decode dimension for the square `.fill` side thumbnail: enough for its
  /// shorter displayed edge at full display resolution, and never more than the full-width
  /// preview asks for. Media without known dimensions keeps the full-width dimension.
  static func thumbnailDecodeDimension(
    for media: Media, scale: CGFloat, fullWidthDimension: Int
  ) -> Int {
    guard let w = media.width, let h = media.height, w > 0, h > 0 else {
      return fullWidthDimension
    }
    let ratio = CGFloat(w) / CGFloat(h)
    let needed = ImageRequest.displayDimension(
      PostQuoteGeometry.thumbnail * max(1, scale) * max(ratio, 1 / ratio))
    return min(needed, fullWidthDimension)
  }

  static func estimatedTextWidth(availableWidth: CGFloat, hasSideThumbnail: Bool) -> CGFloat {
    PostQuoteGeometry.estimatedTextWidth(
      availableWidth: availableWidth, hasSideThumbnail: hasSideThumbnail)
  }

  private var sensitiveSettings: SensitiveMediaSettingsModel? { services.sensitiveMediaSettings }
  private var preferences: PreferencesModel? { services.preferences }
  private var translationSettings: TranslationSettingsModel? { services.translationSettings }
  private var typography: ReadingTypography { display.typography }
  private var imageQuality: ImageQualityPreference { display.imageQuality }

  private func resolveTranslationSnapshot() -> QuoteTranslationSnapshot {
    QuoteTranslationSnapshot.resolve(
      quote: quote, owner: owner, previewOnly: previewOnly, history: history,
      allowsAutomatic: allowsAutomatic, reply: reply,
      preferences: preferences, translationSettings: translationSettings,
      translation: quoteTranslation)
  }

  private func askedQuoteTranslationInput() -> PostTranslationInput {
    QuoteTranslationSnapshot.askedInput(
      quote: quote, owner: owner, previewOnly: previewOnly, history: history,
      allowsAutomatic: allowsAutomatic, reply: reply,
      preferences: preferences, translationSettings: translationSettings,
      translation: quoteTranslation)
  }

  private var quoteLayout: QuoteBodyLayout {
    QuoteBodyLayout(
      previewOnly: previewOnly, history: history, accessibility: dynamicType.isAccessibilitySize)
  }

  private var expansionTitle: String {
    showingFullText ? String(localized: "Show less") : String(localized: "Show more")
  }

  var body: some View {
    let translationSnapshot = resolveTranslationSnapshot()
    Group {
      if let id = quote.id {
        cardContent(translationSnapshot)
          .contentShape(Rectangle())
          .pointerHighlight()
          .gesture(
            TapGesture().onEnded { openQuote(id) },
            including: previewOnly ? .none : .all
          )
          .accessibilityElement(children: .contain)
          .accessibilityIdentifier("view-quoted-post")
      } else {
        cardContent(translationSnapshot)
      }
    }
    .onChange(of: quote.id) { localShowingFullText = false }
    .onChange(of: dynamicType.isAccessibilitySize) {
      if dynamicType.isAccessibilitySize { setShowingFullText(false) }
    }
    .modifier(
      PostTranslationLifecycle(
        translation: quoteTranslation, input: translationSnapshot.input,
        previewOnly: previewOnly || history, pageOwned: false,
        enabled: mirroredTranslation == nil))
  }

  private func cardContent(_ translationSnapshot: QuoteTranslationSnapshot) -> some View {
    let layout = ReadingLayout(display.density)
    let access = quote.mediaAccess(settings: sensitiveSettings?.settings(for: owner))
    // A quote that has neither text nor media still opens; only an unavailable one says so.
    let previewMedia = quote.available && access.isAllowed ? quote.media.first : nil
    let bodyKind = TimelinePostView.quoteBody(available: quote.available, text: quote.text)
    let hasText = bodyKind == .text
    let hasSideThumbnail = previewMedia != nil && hasText && !dynamicType.isAccessibilitySize

    let headerTranslation = headerTranslation(
      translationSnapshot, hasSideThumbnail: hasSideThumbnail)
    let textColumn = VStack(alignment: .leading, spacing: layout.componentSpacing) {
      quoteHeader(headerTranslation)
      if bodyKind == .unavailable {
        PostUnavailableLabel(title: "Quoted post unavailable")
      } else if hasText, let displayed = translationSnapshot.displayedBody {
        if translationSnapshot.hasTranslationControls, headerTranslation == nil {
          quoteTranslationRow(translationSnapshot)
        }
        quoteTextSection(displayed, hasSideThumbnail: hasSideThumbnail)
          .id(translationSnapshot.shownTranslation?.text)
          .transition(TimelinePostView.translationSwap)
        if let bilingual = translationSnapshot.bilingualTranslatedBody {
          bilingualQuoteSection(bilingual, hasSideThumbnail: hasSideThumbnail)
            .id(translationSnapshot.shownTranslation?.text)
            .transition(TimelinePostView.translationSwap)
        }
      }
      if quote.available, access.isMasked, !quote.media.isEmpty {
        Label("Content warning", systemImage: "eye.slash").labelStyle(.readingInline)
          .font(typography.metadata).foregroundStyle(.secondary)
          .accessibilityIdentifier("quote-media-warning")
      }
    }

    return VStack(alignment: .leading, spacing: layout.columnSpacing) {
      if let media = previewMedia, hasSideThumbnail {
        HStack(alignment: .top, spacing: Self.sideThumbnailSpacing) {
          textColumn.frame(maxWidth: .infinity, alignment: .leading)
          quoteMediaPreview(media, count: quote.media.count, hasSideThumbnail: true)
        }
      } else {
        textColumn
        if let media = previewMedia {
          quoteMediaPreview(media, count: quote.media.count, hasSideThumbnail: false)
        }
      }
    }
    .frame(maxWidth: .infinity, minHeight: ReadingStyle.minimumTap, alignment: .leading)
    .readingCard()
  }

  /// The quote's translation control on its header line when the line has room for it, as
  /// `PostRowLayout` decides for the native card.
  private func headerTranslation(
    _ translationSnapshot: QuoteTranslationSnapshot, hasSideThumbnail: Bool
  ) -> PostHeaderTranslation? {
    let hasAvatar = quote.available && (quote.author != nil || quote.authorAvatar != nil)
    guard quote.available, quote.author != nil,
      let control = PostHeaderTranslation.resolve(translationSnapshot, locale: locale)
    else { return nil }
    let lineWidth =
      Self.estimatedTextWidth(availableWidth: availableWidth, hasSideThumbnail: hasSideThumbnail)
      - (hasAvatar ? PostQuoteGeometry.avatar + PostQuoteGeometry.headerSpacing : 0)
    return control.fitsInHeader(
      lineWidth: lineWidth, showsMenu: false, typography: typography,
      accessibilitySize: dynamicType.isAccessibilitySize) ? control : nil
  }

  private func performHeaderTranslation(_ action: PostHeaderTranslation.Action) {
    guard !previewOnly, !history else { return }
    switch action {
    case .toggle: quoteTranslation.toggle(askedQuoteTranslationInput())
    case .retry: quoteTranslation.retry(askedQuoteTranslationInput())
    case .settings: openRoute?.open(.setting(.translation))
    }
  }

  /// The post header's line, "Name ✓ @handle · 2h · 〔译〕Original", after a small avatar. At
  /// accessibility sizes the name, handle and date stack, as the post's own header does.
  @ViewBuilder private func quoteHeader(_ headerTranslation: PostHeaderTranslation?) -> some View {
    let hasAvatar = quote.available && (quote.author != nil || quote.authorAvatar != nil)
    let verified =
      quote.authorVerified == true && preferences?.showVerificationBadge != false
    let handle = preferences?.showAuthorHandle != false ? quote.username : nil
    if dynamicType.isAccessibilitySize {
      VStack(alignment: .leading, spacing: ReadingStyle.lineGap) {
        if hasAvatar { quoteAvatar }
        if let author = quote.author {
          Text(author).font(typography.name).lineLimit(2)
        }
        if let username = quote.username {
          Text("@" + username).font(typography.metadata).foregroundStyle(.secondary)
        }
        if let date = quote.createdAt {
          ReadingDate(date: date).font(typography.metadata).foregroundStyle(.secondary)
        }
      }
    } else if hasAvatar || quote.author != nil || quote.username != nil || quote.createdAt != nil {
      HStack(alignment: .center, spacing: PostQuoteGeometry.headerSpacing) {
        if hasAvatar { quoteAvatar }
        HStack(alignment: .firstTextBaseline, spacing: PostRowMetrics.headerNameBadgeSpacing) {
          if let author = quote.author {
            PostAuthorNameLine(name: author, verified: verified, handle: handle)
          } else if let handle {
            Text(verbatim: "@\(handle)").font(typography.metadata).foregroundStyle(.secondary)
              .lineLimit(1)
          }
          if let date = quote.createdAt { PostTimeSuffix(date: date) }
          if let headerTranslation {
            PostHeaderTranslationControl(translation: headerTranslation) {
              performHeaderTranslation($0)
            }
          }
        }
      }
    }
  }

  private var quoteAvatar: some View {
    ReadingAvatar(
      url: quote.authorAvatar, owner: owner, images: images,
      environment: environment, diameter: TimelinePostView.quoteAvatar
    ).accessibilityHidden(true)
  }

  @ViewBuilder private func quoteTranslationRow(
    _ translationSnapshot: QuoteTranslationSnapshot
  ) -> some View {
    Group {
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
        .accessibilityIdentifier("quote-translation-unavailable")
      case .failed:
        let reason = translationSnapshot.failureReason ?? .failed
        HStack(
          alignment: .firstTextBaseline, spacing: ReadingLayout(display.density).componentSpacing
        ) {
          Text(translationErrorMessage(reason)).foregroundStyle(.secondary)
          if reason == .unauthorized || reason == .missingAPIKey {
            ReadingActionButton(
              title: String(localized: "Settings"), identifier: "quote-translation-settings",
              titleSize: typography.captionSize
            ) {
              openRoute?.open(.setting(.translation))
            }
          } else {
            ReadingActionButton(
              title: String(localized: "Retry"), identifier: "quote-translation-retry",
              titleSize: typography.captionSize
            ) {
              quoteTranslation.retry(askedQuoteTranslationInput())
            }
          }
        }
        .accessibilityIdentifier("quote-translation-failed")
      case .idle, .translated:
        if let result = translationSnapshot.shownTranslation {
          HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text(TimelinePostView.translatedBy(result, locale: locale)).foregroundStyle(.secondary)
              .accessibilityIdentifier("quote-translation")
            Text(verbatim: "·").foregroundStyle(.secondary).accessibilityHidden(true)
            ReadingActionButton(
              title: String(localized: "Show original"), identifier: "quote-translate",
              titleSize: typography.captionSize
            ) {
              quoteTranslation.toggle(askedQuoteTranslationInput())
            }
          }
          .readingContextMenu {
            Button("Retranslate", systemImage: "arrow.clockwise") {
              quoteTranslation.retranslate(askedQuoteTranslationInput())
            }
            .accessibilityIdentifier("quote-retranslate")
          }
        } else if translationSnapshot.canTranslate {
          ReadingActionButton(
            title: String(localized: "Show translation"), identifier: "quote-translate",
            titleSize: typography.captionSize
          ) {
            quoteTranslation.toggle(askedQuoteTranslationInput())
          }
        }
      }
    }
    .font(typography.caption)
    .frame(minHeight: PostQuoteGeometry.translationMinHeight, alignment: .leading)
    .zIndex(1)
  }

  @ViewBuilder private func bilingualQuoteSection(
    _ translated: ReadingBody, hasSideThumbnail: Bool
  ) -> some View {
    let size = typography.nameSize
    let quoteTextWidth = Self.estimatedTextWidth(
      availableWidth: availableWidth, hasSideThumbnail: hasSideThumbnail)
    HStack(alignment: .top, spacing: PostQuoteGeometry.bilingualBarSpacing) {
      Capsule().fill(.tertiary)
        .frame(width: PostRowMetrics.bilingualBarWidth)
      PostBodyTextView(
        text: translated.text,
        script: translated.script,
        width: PostQuoteGeometry.bilingualTextWidth(quoteTextWidth: quoteTextWidth),
        fontSize: size,
        lineHeight: display.lineHeight,
        selectable: false,
        interactive: !previewOnly,
        accessibilityIdentifier: "quote-bilingual-translation")
    }
    .padding(.top, PostQuoteGeometry.bilingualTopPadding)
  }

  @ViewBuilder private func quoteTextSection(
    _ body: ReadingBody, hasSideThumbnail: Bool
  ) -> some View {
    let script = body.script
    let isRTL = script.rightToLeft
    let size = typography.nameSize
    let quoteTextWidth = Self.estimatedTextWidth(
      availableWidth: availableWidth, hasSideThumbnail: hasSideThumbnail)
    let spacing = CGFloat(display.lineHeight.spacing(size: Double(size), cjk: script.cjk))
    let limit = quoteLayout.lineLimit(revealed: showingFullText)
    let showMoreTitle = String(localized: "Show more")
    let tailMetrics: PostBodyTail.Metrics? = {
      guard limit != nil else { return nil }
      if quoteLayout.canToggleInPlace {
        return PostBodyTail.Metrics(
          link: ReadingActionButton.titleWidth(showMoreTitle, size: size),
          ellipsis: ReadingActionButton.titleWidth(PostBodyTail.mark, size: size),
          gap: (size / 4).rounded())
      }
      return PostBodyTail.Metrics(
        link: 0,
        ellipsis: ReadingActionButton.titleWidth(PostBodyTail.mark, size: size),
        gap: 0)
    }()
    let layout = PostTextLayoutCache.shared.layout(
      attributed: body.text,
      width: max(1, quoteTextWidth),
      fontSize: size,
      lineSpacing: spacing,
      lineLimit: limit,
      defaultRightToLeft: isRTL,
      tailMetrics: tailMetrics)

    VStack(alignment: isRTL ? .trailing : .leading, spacing: 0) {
      PostBodyTextView(
        layout: layout,
        attributed: body.text,
        showMoreTitle: (limit != nil && quoteLayout.canToggleInPlace) ? showMoreTitle : nil,
        showMoreIdentifier: (limit != nil && quoteLayout.canToggleInPlace) ? "quote-expand" : nil,
        onExpand: (limit != nil && quoteLayout.canToggleInPlace) ? { toggleFullText() } : nil,
        selectable: false,
        interactive: !previewOnly,
        accessibilityIdentifier: "quote-post-text")
      if quoteLayout.canToggleInPlace, showingFullText,
        layout.lines.count > QuoteBodyLayout.defaultLineLimit
      {
        ReadingActionButton(
          title: expansionTitle, identifier: "quote-expand", titleSize: size
        ) { toggleFullText() }
        .buttonStyle(.plain)
        .transition(.identity)
      }
    }
    .zIndex(1)
  }

  private func toggleFullText() {
    let next = !showingFullText
    if activeRowState != nil, quoteStateKey != nil {
      // The list moves the row and the rows below (`applyRowHeightChange`).
      setShowingFullText(next)
    } else {
      withAnimation(ReadingStyle.motion(reduced: reduceMotion)) { setShowingFullText(next) }
    }
  }

  /// A still of the quoted post's first media item; the card itself opens the post.
  @ViewBuilder private func quoteMediaPreview(
    _ media: Media, count: Int, hasSideThumbnail: Bool
  ) -> some View {
    // The preview's own size comes first: the still fills it, so a wide or tall picture is cut
    // at this frame and its corners instead of reaching out of the card.
    Color.clear
      .frame(
        width: hasSideThumbnail ? TimelinePostView.quoteThumbnail : nil,
        height: hasSideThumbnail
          ? TimelinePostView.quoteThumbnail
          : PostQuoteGeometry.fullWidthMediaHeight(availableWidth: availableWidth)
      )
      .overlay {
        if let request = TimelineImageRequestPlanner.quoteMediaRequest(
          media: media, hasSideThumbnail: hasSideThumbnail, columnWidth: availableWidth,
          owner: owner, imageQuality: imageQuality, environment: environment, scale: scale)
        {
          RemoteImage(
            request: request,
            loader: images, contentMode: .fill, showsRetryControl: false)
        } else {
          Rectangle().fill(ReadingStyle.placeholderFill)
        }
      }
      .overlay {
        if media.kind == .video || media.kind == .animatedGIF {
          Image(systemName: "play.fill").font(.caption.weight(.semibold))
            .padding(MediaBadgeMetrics.symbolPadding).mediaBadge(in: Circle())
        }
      }
      .overlay(alignment: .bottomTrailing) {
        if count > 1 {
          Text(verbatim: "+\(count - 1)").mediaBadgeLabel().padding(MediaBadgeMetrics.inset)
        }
      }
      // Inside the quote card, so its corner follows the card's.
      .clipShape(RoundedRectangle(cornerRadius: ReadingStyle.concentric()))
      .hairline(cornerRadius: ReadingStyle.concentric())
      .accessibilityElement()
      .accessibilityLabel(media.alt ?? String(localized: "Post media"))
      .accessibilityIdentifier("quote-media-preview")
  }
}
