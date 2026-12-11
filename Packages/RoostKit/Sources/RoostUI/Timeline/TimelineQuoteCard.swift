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
  let openQuote: (PostIdentity) -> Void

  @Environment(\.readingDisplay) private var display
  @Environment(\.readingServices) private var services
  @Environment(\.openRoute) private var openRoute
  @Environment(\.locale) private var locale
  @Environment(\.dynamicTypeSize) private var dynamicType
  @Environment(\.displayScale) private var scale
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  @State private var showingFullText = false
  @State private var collapsedTextHeight: CGFloat = 0
  @State private var fullTextHeight: CGFloat = 0
  @State private var quoteTextWidth: CGFloat = 240
  @State private var quoteTranslation = PostTranslationModel()

  private var sensitiveSettings: SensitiveMediaSettingsModel? { services.sensitiveMediaSettings }
  private var preferences: PreferencesModel? { services.preferences }
  private var translationSettings: TranslationSettingsModel? { services.translationSettings }
  private var typography: ReadingTypography { display.typography }
  private var imageQuality: ImageQualityPreference { display.imageQuality }

  private var isUsingCloudTranslation: Bool {
    translationSettings?.isUsingCloudService == true
  }

  private var resolvedQuoteSourceLanguage: String? {
    let raw = quote.text.map { String($0.characters) }
    return TranslationLanguageDetector.resolveSourceLanguage(
      declared: quote.language, embeddedSource: quote.translation?.sourceLanguage, text: raw)
  }

  private var effectiveAutomaticQuoteTranslation: Bool {
    guard preferences?.translationDisplayMode != .original,
      preferences?.automaticTranslation == true,
      preferences?.autoTranslateQuotes != false
    else { return false }
    if let skipped = preferences?.translationSkipLanguages,
      skipped.shouldSkip(sourceLanguage: resolvedQuoteSourceLanguage)
    {
      return false
    }
    if isUsingCloudTranslation {
      return translationSettings?.isActiveCloudServiceReadyForAuto == true
    }
    return true
  }

  private var showsQuoteTranslation: Bool {
    !previewOnly && !history
      && (preferences?.previewTranslation != false || effectiveAutomaticQuoteTranslation)
  }

  private var canTranslateQuote: Bool {
    guard quote.available, !history, !previewOnly, quote.id != nil,
      quote.text?.characters.isEmpty == false
    else { return false }
    if isUsingCloudTranslation { return true }
    return quote.translation != nil || quote.translatable == true
  }

  private var effectiveTargetIdentifier: String {
    TranslationTargetLanguage.effectiveIdentifier(
      configured: preferences?.translationTargetLanguage ?? TranslationTargetLanguage.appLocaleCode,
      preferredLocalization: Bundle.main.preferredLocalizations.first)
  }

  private var quoteTranslationTarget: String {
    isUsingCloudTranslation
      ? effectiveTargetIdentifier
      : XPostTranslation.target(for: effectiveTargetIdentifier)
  }

  private var quoteTranslationBinding: PostTranslationRequest? {
    quoteTranslationRequest(asked: false)
  }

  private func quoteTranslationRequest(asked: Bool) -> PostTranslationRequest? {
    let wanted =
      asked || quoteTranslation.hasRequest
      || (canTranslateQuote && effectiveAutomaticQuoteTranslation)
    guard wanted, let id = quote.id, let revision = quote.textRevision else { return nil }
    let providerKey = translationSettings?.activeProviderKey ?? RoostDomain.Translation.xProvider
    let fingerprint = translationSettings?.activeConfigurationFingerprint ?? "x-v1"
    let sourceText: String? =
      providerKey == RoostDomain.Translation.xProvider
      ? nil : quote.text.map { String($0.characters) }
    return PostTranslationRequest(
      owner: owner, post: id, textRevision: revision, target: quoteTranslationTarget,
      sourceText: sourceText, providerKey: providerKey, configurationFingerprint: fingerprint)
  }

  private var quoteTranslationInput: PostTranslationInput {
    quoteTranslationInput(asked: false)
  }

  private func quoteTranslationInput(asked: Bool) -> PostTranslationInput {
    PostTranslationInput(
      request: quoteTranslationRequest(asked: asked),
      embedded: isUsingCloudTranslation ? nil : quote.translation,
      automatic: effectiveAutomaticQuoteTranslation,
      eligible: canTranslateQuote,
      active: !previewOnly && !history)
  }

  private var shownQuoteTranslation: RoostDomain.Translation? {
    guard showsQuoteTranslation else { return nil }
    let request = quoteTranslationBinding
    return quoteTranslation.displayState(for: request)
      .visibleTranslation(for: request?.textRevision)
  }

  private var displayedQuoteText: AttributedString? {
    guard let original = quote.text else { return nil }
    guard let shown = shownQuoteTranslation else { return original }
    if preferences?.translationDisplayMode == .bilingual { return original }
    return shown.rendered(original: quote.textDocument)
  }

  private var bilingualQuoteTranslationText: AttributedString? {
    guard preferences?.translationDisplayMode == .bilingual,
      let shown = shownQuoteTranslation
    else { return nil }
    return shown.rendered(original: quote.textDocument)
  }

  private var hasQuoteTranslationControls: Bool {
    guard showsQuoteTranslation else { return false }
    switch quoteTranslation.displayState(for: quoteTranslationBinding) {
    case .translating, .unavailable, .failed: return true
    case .idle, .translated: return shownQuoteTranslation != nil || canTranslateQuote
    }
  }

  private var quoteLayout: QuoteBodyLayout {
    QuoteBodyLayout(
      previewOnly: previewOnly, history: history, accessibility: dynamicType.isAccessibilitySize)
  }

  private var quoteOverflows: Bool {
    quoteLayout.canCollapse && mayOverflow && fullTextHeight > collapsedTextHeight + 1
  }
  /// A quote too short to reach its line limit needs no hidden copy to measure the other state.
  private var mayOverflow: Bool {
    guard let text = displayedQuoteText else { return false }
    return TextLineBound.mayExceed(
      text, lines: QuoteBodyLayout.defaultLineLimit, width: quoteTextWidth,
      size: typography.nameSize)
  }

  private var expansionTitle: String {
    showingFullText ? String(localized: "Show less") : String(localized: "Show more")
  }

  var body: some View {
    Group {
      if let id = quote.id {
        cardContent
          .contentShape(Rectangle())
          .pointerHighlight()
          .gesture(
            TapGesture().onEnded { openQuote(id) },
            including: previewOnly ? .none : .all
          )
          .accessibilityElement(children: .contain)
          .accessibilityIdentifier("view-quoted-post")
      } else {
        cardContent
      }
    }
    .onChange(of: quote.id) { showingFullText = false }
    .onChange(of: dynamicType.isAccessibilitySize) {
      if dynamicType.isAccessibilitySize { showingFullText = false }
    }
    .modifier(
      PostTranslationLifecycle(
        translation: quoteTranslation, input: quoteTranslationInput,
        previewOnly: previewOnly || history, pageOwned: false))
  }

  private var cardContent: some View {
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
      } else if hasText, let text = displayedQuoteText {
        if hasQuoteTranslationControls {
          quoteTranslationRow
        }
        quoteTextSection(text)
        if let bilingual = bilingualQuoteTranslationText {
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
      if let media = previewMedia, hasText, !dynamicType.isAccessibilitySize {
        HStack(alignment: .top, spacing: 10) {
          textColumn.frame(maxWidth: .infinity, alignment: .leading)
          quoteMediaPreview(media, count: quote.media.count)
            .frame(width: TimelinePostView.quoteThumbnail, height: TimelinePostView.quoteThumbnail)
        }
      } else {
        textColumn
        if let media = previewMedia {
          quoteMediaPreview(media, count: quote.media.count)
            .frame(maxWidth: .infinity)
            .frame(
              height: min(TimelinePostView.quoteMediaHeight, max(1, availableWidth - 24) * 9 / 16))
        }
      }
    }
    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
    .readingCard()
  }

  @ViewBuilder private var quoteTranslationRow: some View {
    let state = quoteTranslation.displayState(for: quoteTranslationBinding)
    Group {
      switch state {
      case .translating:
        Text("Translating…").foregroundStyle(.secondary)
      case .unavailable:
        Text(
          isUsingCloudTranslation
            ? "The selected translation service isn't available."
            : "X translation isn't available for this post right now."
        )
        .foregroundStyle(.secondary)
        .accessibilityIdentifier("quote-translation-unavailable")
      case .failed:
        let reason = quoteTranslation.failureReason(for: quoteTranslationBinding) ?? .failed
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
              quoteTranslation.retry(quoteTranslationInput(asked: true))
            }
          }
        }
        .accessibilityIdentifier("quote-translation-failed")
      case .idle, .translated:
        if let result = shownQuoteTranslation {
          HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text(TimelinePostView.translatedBy(result, locale: locale)).foregroundStyle(.secondary)
              .accessibilityIdentifier("quote-translation")
            Text(verbatim: "·").foregroundStyle(.secondary).accessibilityHidden(true)
            ReadingActionButton(
              title: String(localized: "Show original"), identifier: "quote-translate"
            ) {
              quoteTranslation.toggle(quoteTranslationInput(asked: true))
            }
          }
          .contextMenu {
            Button("Retranslate", systemImage: "arrow.clockwise") {
              quoteTranslation.retranslate(quoteTranslationInput(asked: true))
            }
            .accessibilityIdentifier("quote-retranslate")
          }
        } else if canTranslateQuote {
          ReadingActionButton(
            title: String(localized: "Show translation"), identifier: "quote-translate"
          ) {
            quoteTranslation.toggle(quoteTranslationInput(asked: true))
          }
        }
      }
    }
    .font(.caption)
    .frame(minHeight: 36, alignment: .leading)
    .zIndex(1)
  }

  @ViewBuilder private func bilingualQuoteSection(_ text: AttributedString) -> some View {
    let script = TextScript(text)
    let isRTL = script.rightToLeft
    let size = typography.nameSize
    HStack(alignment: .top, spacing: 6) {
      RoundedRectangle(cornerRadius: 1.5)
        .fill(Color.accentColor.opacity(0.45))
        .frame(width: 2.5)
      Text(text)
        .font(.system(size: size))
        .readingLineSpacing(cjk: script.cjk, size: size)
        .multilineTextAlignment(isRTL ? .trailing : .leading)
        .frame(maxWidth: .infinity, alignment: isRTL ? .trailing : .leading)
        .environment(\.layoutDirection, isRTL ? .rightToLeft : .leftToRight)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityIdentifier("quote-bilingual-translation")
    }
    .padding(.top, 2)
  }

  @ViewBuilder private func quoteTextSection(_ text: AttributedString) -> some View {
    let script = (shownQuoteTranslation == nil || preferences?.translationDisplayMode == .bilingual)
      ? (quote.script ?? TextScript(text)) : TextScript(text)
    let isRTL = script.rightToLeft
    let size = typography.nameSize
    let cutShort = quoteLayout.canToggleInPlace && !showingFullText && quoteOverflows
    let tail =
      cutShort
      ? PostBodyTail.Metrics(
        link: ReadingActionButton.titleWidth(expansionTitle, size: size),
        ellipsis: ReadingActionButton.titleWidth(PostBodyTail.mark, size: size),
        gap: (size / 4).rounded())
      : nil
    let needsHeightMeasurement = quoteLayout.canCollapse && mayOverflow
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
        tail: tail, size: size, rightToLeft: isRTL
      )
      .onGeometryChange(
        for: CGSize.self,
        of: { CGSize(width: $0.size.width, height: needsHeightMeasurement ? $0.size.height : 0) }
      ) { measured in
        let nextWidth = max(1, measured.width)
        let widthMatters =
          abs(quoteTextWidth - nextWidth) > 0.5
          && quoteLayout.canCollapse
          && TextLineBound.mayExceed(
            text, lines: QuoteBodyLayout.defaultLineLimit, width: min(quoteTextWidth, nextWidth),
            size: size)
        if widthMatters { quoteTextWidth = nextWidth }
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
      if quoteLayout.canToggleInPlace, showingFullText, quoteOverflows {
        ReadingActionButton(
          title: expansionTitle, identifier: "quote-expand", titleSize: size
        ) { toggleFullText() }
        .buttonStyle(.plain)
      }
    }
    .zIndex(1)
  }

  @ViewBuilder private func quoteTextTail(
    _ content: some View, tail: PostBodyTail.Metrics?, size: CGFloat, rightToLeft: Bool
  ) -> some View {
    if quoteLayout.canToggleInPlace {
      content
        .textRenderer(
          PostBodyTailRenderer(
            metrics: tail, width: quoteTextWidth, size: size, rightToLeft: rightToLeft)
        )
        .overlayPreferenceValue(Text.LayoutKey.self) { layouts in
          if let tail, let text = layouts.first, let last = text.layout.last,
            let placed = PostBodyTail.resolve(
              layout: text.layout, width: quoteTextWidth, metrics: tail, rightToLeft: rightToLeft)
          {
            GeometryReader { proxy in
              let origin = proxy[text.origin]
              ReadingActionButton(
                title: expansionTitle, identifier: "quote-expand", titleSize: size
              ) { toggleFullText() }
              .frame(width: 0, height: 0, alignment: .leading)
              .position(
                x: origin.x + placed.link, y: origin.y + last.typographicBounds.rect.midY)
            }
          }
        }
    } else {
      content
    }
  }

  private func toggleFullText() {
    withAnimation(reduceMotion ? nil : .snappy(duration: 0.25)) { showingFullText.toggle() }
  }

  /// A still of the quoted post's first media item; the card itself opens the post.
  @ViewBuilder private func quoteMediaPreview(_ media: Media, count: Int) -> some View {
    Group {
      if let url = media.previewURL, let resource = try? ImageVariantResolver.resolve(url) {
        RemoteImage(
          request: ImageRequest(
            resource: resource, access: .account(owner), preference: imageQuality,
            environment: environment,
            maximumDimension: ImageRequest.displayDimension(availableWidth * scale)),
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
