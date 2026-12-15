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
  @State private var collapsedTextHeight: CGFloat = 0
  @State private var fullTextHeight: CGFloat = 0
  @State private var measuredQuoteTextWidth: CGFloat? = nil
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
  private var quoteTranslation: PostTranslationModel {
    if let activeRowState, let quoteStateKey {
      return activeRowState.translation(for: quoteStateKey)
    }
    return quoteTranslationBox.value
  }

  static let sideThumbnailSpacing: CGFloat = 10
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
      TimelinePostView.quoteThumbnail * max(1, scale) * max(ratio, 1 / ratio))
    return min(needed, fullWidthDimension)
  }

  static func estimatedTextWidth(availableWidth: CGFloat, hasSideThumbnail: Bool) -> CGFloat {
    let inner = availableWidth - 2 * ReadingStyle.cardInset
    let deduction = hasSideThumbnail ? TimelinePostView.quoteThumbnail + sideThumbnailSpacing : 0
    return max(1, inner - deduction)
  }

  private var sensitiveSettings: SensitiveMediaSettingsModel? { services.sensitiveMediaSettings }
  private var preferences: PreferencesModel? { services.preferences }
  private var translationSettings: TranslationSettingsModel? { services.translationSettings }
  private var typography: ReadingTypography { display.typography }
  private var imageQuality: ImageQualityPreference { display.imageQuality }

  private func resolveTranslationSnapshot() -> QuoteTranslationSnapshot {
    QuoteTranslationSnapshot.resolve(
      quote: quote, owner: owner, previewOnly: previewOnly, history: history,
      preferences: preferences, translationSettings: translationSettings,
      translation: quoteTranslation)
  }

  private func askedQuoteTranslationInput() -> PostTranslationInput {
    QuoteTranslationSnapshot.askedInput(
      quote: quote, owner: owner, previewOnly: previewOnly, history: history,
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
        previewOnly: previewOnly || history, pageOwned: false))
  }

  private func cardContent(_ translationSnapshot: QuoteTranslationSnapshot) -> some View {
    // At accessibility sizes the name, handle and date stack, as the post's own header does.
    let header =
      dynamicType.isAccessibilitySize
      ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
      : AnyLayout(HStackLayout(alignment: .center, spacing: 6))
    let access = quote.mediaAccess(settings: sensitiveSettings?.settings(for: owner))
    // A quote that has neither text nor media still opens; only an unavailable one says so.
    let previewMedia = quote.available && access.isAllowed ? quote.media.first : nil
    let bodyKind = TimelinePostView.quoteBody(available: quote.available, text: quote.text)
    let hasText = bodyKind == .text
    let hasSideThumbnail = previewMedia != nil && hasText && !dynamicType.isAccessibilitySize

    let textColumn = VStack(alignment: .leading, spacing: 5) {
      header {
        if quote.available, quote.author != nil || quote.authorAvatar != nil {
          ReadingAvatar(
            url: quote.authorAvatar, owner: owner, images: images,
            environment: environment, diameter: TimelinePostView.quoteAvatar
          ).accessibilityHidden(true)
        }
        if let author = quote.author {
          // The name keeps one line beside the avatar; the handle and date give way first.
          Text(author).font(typography.name)
            .lineLimit(dynamicType.isAccessibilitySize ? 2 : 1).layoutPriority(1)
        }
        if let username = quote.username {
          Text("@" + username).font(typography.metadata).foregroundStyle(.secondary)
            .lineLimit(1)
        }
        if let date = quote.createdAt {
          ReadingDate(date: date).font(typography.metadata).foregroundStyle(.secondary)
            .lineLimit(1)
        }
      }
      if bodyKind == .unavailable {
        Text("Quoted post unavailable").foregroundStyle(.secondary)
      } else if hasText, let displayed = translationSnapshot.displayedBody {
        if translationSnapshot.hasTranslationControls {
          quoteTranslationRow(translationSnapshot)
        }
        quoteTextSection(displayed, hasSideThumbnail: hasSideThumbnail)
        if let bilingual = translationSnapshot.bilingualTranslatedBody {
          bilingualQuoteSection(bilingual)
        }
      }
      if quote.available, access.isMasked, !quote.media.isEmpty {
        Label("Content warning", systemImage: "eye.slash")
          .font(typography.metadata).foregroundStyle(.secondary)
          .accessibilityIdentifier("quote-media-warning")
      }
    }

    return VStack(alignment: .leading, spacing: ReadingStyle.columnSpacing) {
      if let media = previewMedia, hasSideThumbnail {
        HStack(alignment: .top, spacing: Self.sideThumbnailSpacing) {
          textColumn.frame(maxWidth: .infinity, alignment: .leading)
          quoteMediaPreview(
            media, count: quote.media.count,
            maximumDimension: Self.thumbnailDecodeDimension(
              for: media, scale: scale,
              fullWidthDimension: ImageRequest.displayDimension(availableWidth * scale))
          )
          .frame(width: TimelinePostView.quoteThumbnail, height: TimelinePostView.quoteThumbnail)
        }
      } else {
        textColumn
        if let media = previewMedia {
          quoteMediaPreview(
            media, count: quote.media.count,
            maximumDimension: ImageRequest.displayDimension(availableWidth * scale)
          )
          .frame(maxWidth: .infinity)
          .frame(
            height: min(TimelinePostView.quoteMediaHeight, max(1, availableWidth - 24) * 9 / 16))
        }
      }
    }
    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
    .readingCard()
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
        HStack(alignment: .firstTextBaseline, spacing: ReadingStyle.componentSpacing) {
          Text(translationErrorMessage(reason)).foregroundStyle(.secondary)
          if reason == .unauthorized || reason == .missingAPIKey {
            ReadingActionButton(
              title: String(localized: "Settings"), identifier: "quote-translation-settings"
            ) {
              openRoute?.open(.setting(.translation))
            }
          } else {
            ReadingActionButton(
              title: String(localized: "Retry"), identifier: "quote-translation-retry"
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
              title: String(localized: "Show original"), identifier: "quote-translate"
            ) {
              quoteTranslation.toggle(askedQuoteTranslationInput())
            }
          }
          .contextMenu {
            Button("Retranslate", systemImage: "arrow.clockwise") {
              quoteTranslation.retranslate(askedQuoteTranslationInput())
            }
            .accessibilityIdentifier("quote-retranslate")
          }
        } else if translationSnapshot.canTranslate {
          ReadingActionButton(
            title: String(localized: "Show translation"), identifier: "quote-translate"
          ) {
            quoteTranslation.toggle(askedQuoteTranslationInput())
          }
        }
      }
    }
    .font(.caption)
    .frame(minHeight: 36, alignment: .leading)
    .zIndex(1)
  }

  @ViewBuilder private func bilingualQuoteSection(_ translated: ReadingBody) -> some View {
    let isRTL = translated.script.rightToLeft
    let size = typography.nameSize
    HStack(alignment: .top, spacing: 6) {
      RoundedRectangle(cornerRadius: 1.5)
        .fill(Color.accentColor.opacity(0.45))
        .frame(width: 2.5)
      Text(translated.text)
        .font(.system(size: size))
        .readingLineSpacing(cjk: translated.script.cjk, size: size)
        .multilineTextAlignment(isRTL ? .trailing : .leading)
        .frame(maxWidth: .infinity, alignment: isRTL ? .trailing : .leading)
        .environment(\.layoutDirection, isRTL ? .rightToLeft : .leftToRight)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityIdentifier("quote-bilingual-translation")
    }
    .padding(.top, 2)
  }

  @ViewBuilder private func quoteTextSection(
    _ body: ReadingBody, hasSideThumbnail: Bool
  ) -> some View {
    let text = body.text
    let script = body.script
    let isRTL = script.rightToLeft
    let size = typography.nameSize
    let estimatedTextWidth = Self.estimatedTextWidth(
      availableWidth: availableWidth, hasSideThumbnail: hasSideThumbnail)
    let activeQuoteTextWidth = measuredQuoteTextWidth ?? estimatedTextWidth
    // A quote too short to reach its line limit needs no hidden copy to measure the other state.
    let mayOverflow =
      quoteLayout.canCollapse
      && TextLineBound.mayExceed(
        text, lines: QuoteBodyLayout.defaultLineLimit, width: activeQuoteTextWidth, size: size)
    let overflows = mayOverflow && fullTextHeight > collapsedTextHeight + 1
    let cutShort = quoteLayout.canToggleInPlace && !showingFullText && overflows
    let tail =
      cutShort
      ? PostBodyTail.Metrics(
        link: ReadingActionButton.titleWidth(expansionTitle, size: size),
        ellipsis: ReadingActionButton.titleWidth(PostBodyTail.mark, size: size),
        gap: (size / 4).rounded())
      : nil
    let needsHeightMeasurement = mayOverflow
    VStack(alignment: isRTL ? .trailing : .leading, spacing: 0) {
      quoteTextTail(
        Text(text).font(.system(size: size))
          .readingLineSpacing(cjk: script.cjk, size: size)
          .multilineTextAlignment(isRTL ? .trailing : .leading)
          .frame(maxWidth: .infinity, alignment: isRTL ? .trailing : .leading)
          .environment(\.layoutDirection, isRTL ? .rightToLeft : .leftToRight)
          .lineLimit(quoteLayout.lineLimit(revealed: showingFullText))
          .fixedSize(horizontal: false, vertical: true)
          .accessibilityIdentifier("quote-post-text"),
        tail: tail, width: activeQuoteTextWidth, size: size, rightToLeft: isRTL
      )
      .onGeometryChange(
        for: CGSize.self,
        of: { CGSize(width: $0.size.width, height: needsHeightMeasurement ? $0.size.height : 0) }
      ) { measured in
        let nextWidth = max(1, measured.width)
        let widthMatters =
          abs(activeQuoteTextWidth - nextWidth) > 0.5
          && quoteLayout.canCollapse
          && TextLineBound.mayExceed(
            text, lines: QuoteBodyLayout.defaultLineLimit,
            width: min(activeQuoteTextWidth, nextWidth), size: size)
        if widthMatters {
          measuredQuoteTextWidth = abs(estimatedTextWidth - nextWidth) <= 0.5 ? nil : nextWidth
        }
        if needsHeightMeasurement {
          if showingFullText {
            if abs(fullTextHeight - measured.height) > 0.5 { fullTextHeight = measured.height }
          } else {
            if abs(collapsedTextHeight - measured.height) > 0.5 {
              collapsedTextHeight = measured.height
            }
          }
        }
      }
      .background(alignment: .topLeading) {
        if needsHeightMeasurement {
          // Measure the complementary state (full when collapsed, clamped when expanded) at the
          // exact same column width and typography so short quotes and width/size changes never
          // show a redundant expand/collapse control.
          Text(text).font(.system(size: size))
            .readingLineSpacing(cjk: script.cjk, size: size)
            .multilineTextAlignment(isRTL ? .trailing : .leading)
            .frame(maxWidth: .infinity, alignment: isRTL ? .trailing : .leading)
            .environment(\.layoutDirection, isRTL ? .rightToLeft : .leftToRight)
            .lineLimit(showingFullText ? QuoteBodyLayout.defaultLineLimit : nil)
            .fixedSize(horizontal: false, vertical: true)
            .hidden().accessibilityHidden(true)
            .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { height in
              if showingFullText {
                if abs(collapsedTextHeight - height) > 0.5 { collapsedTextHeight = height }
              } else {
                if abs(fullTextHeight - height) > 0.5 { fullTextHeight = height }
              }
            }
        }
      }
      if quoteLayout.canToggleInPlace, showingFullText, overflows {
        ReadingActionButton(
          title: expansionTitle, identifier: "quote-expand", titleSize: size
        ) { toggleFullText() }
        .buttonStyle(.plain)
        .transition(.identity)
      }
    }
    .zIndex(1)
  }

  @ViewBuilder private func quoteTextTail(
    _ content: some View, tail: PostBodyTail.Metrics?, width: CGFloat, size: CGFloat,
    rightToLeft: Bool
  ) -> some View {
    if quoteLayout.canToggleInPlace {
      content
        .textRenderer(
          PostBodyTailRenderer(
            metrics: tail, width: width, size: size, rightToLeft: rightToLeft)
        )
        .overlayPreferenceValue(Text.LayoutKey.self) { layouts in
          if let tail, let text = layouts.first, let last = text.layout.last,
            let placed = PostBodyTail.resolve(
              layout: text.layout, width: width, metrics: tail, rightToLeft: rightToLeft)
          {
            GeometryReader { proxy in
              let origin = proxy[text.origin]
              ReadingActionButton(
                title: String(localized: "Show more"), identifier: "quote-expand", titleSize: size
              ) { toggleFullText() }
              .frame(width: 0, height: 0, alignment: .leading)
              .position(
                x: origin.x + placed.link, y: origin.y + last.typographicBounds.rect.midY
              )
              .transition(.identity)
            }
          }
        }
    } else {
      content
    }
  }

  private func toggleFullText() {
    let next = !showingFullText
    withAnimation(reduceMotion ? nil : .snappy(duration: 0.25)) { setShowingFullText(next) }
  }

  /// A still of the quoted post's first media item; the card itself opens the post.
  @ViewBuilder private func quoteMediaPreview(
    _ media: Media, count: Int, maximumDimension: Int
  ) -> some View {
    Group {
      if let url = media.previewURL, let resource = try? ImageVariantResolver.resolve(url) {
        RemoteImage(
          request: ImageRequest(
            resource: resource, access: .account(owner), preference: imageQuality,
            environment: environment, maximumDimension: maximumDimension),
          loader: images, contentMode: .fill, showsRetryControl: false)
      } else {
        Rectangle().fill(.quaternary)
      }
    }
    .overlay {
      if media.kind == .video || media.kind == .animatedGIF {
        Image(systemName: "play.fill").font(.caption)
          .padding(6).mediaBadge(in: Circle())
      }
    }
    .overlay(alignment: .bottomTrailing) {
      if count > 1 {
        Text(verbatim: "+\(count - 1)").font(.caption2.weight(.semibold).monospacedDigit())
          .padding(.horizontal, 5).padding(.vertical, 2)
          .mediaBadge(in: Capsule()).padding(4)
      }
    }
    // Inside the quote card, so its corner follows the card's.
    .clipShape(RoundedRectangle(cornerRadius: ReadingStyle.concentric()))
    .mediaHairline(cornerRadius: ReadingStyle.concentric())
    .accessibilityElement()
    .accessibilityLabel(media.alt ?? String(localized: "Post media"))
    .accessibilityIdentifier("quote-media-preview")
  }
}
