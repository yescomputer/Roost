import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import ImageIO
import RoostDomain
import RoostText
import SwiftUI
import UniformTypeIdentifiers

nonisolated struct PostImageArtifact: Sendable {
  let image: CGImage
  let png: Data
  var width: Int { image.width }
  var height: Int { image.height }
}

nonisolated enum PostImageQRCodeGenerator {
  static func make(url: URL, pixelDimension: Int = 144) -> CGImage? {
    let string = url.absoluteString
    guard !string.isEmpty, string.utf8.count <= 1_024 else { return nil }
    let filter = CIFilter.qrCodeGenerator()
    filter.message = Data(string.utf8)
    filter.correctionLevel = "M"
    guard let output = filter.outputImage else { return nil }
    let extent = output.extent.integral
    guard extent.width > 0, extent.height > 0 else { return nil }
    let scale = max(1, CGFloat(pixelDimension) / max(extent.width, extent.height))
    let scaled = output.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
    let context = CIContext(options: [.useSoftwareRenderer: true])
    return context.createCGImage(scaled, from: scaled.extent.integral)
  }
}

/// Separate static tree: no network tasks, UIKit surfaces, players, buttons or live counters.
/// The poster draws everything in its own ink: secondary text and rules are that ink at a lower
/// opacity, never the system's secondary colour, so the paper theme keeps its tint.
struct PostImageCanvas: View {
  /// The poster's own measures. Gaps and corners come from `ReadingStyle`; these are the ones
  /// only a poster has.
  private nonisolated enum Metrics {
    static let margin: CGFloat = 24
    static let sectionSpacing: CGFloat = 20
    static let quoteInset: CGFloat = ReadingStyle.groupGap
    static let avatar: CGFloat = 48
    static let qrCode: CGFloat = 72
    static let qrCodeMargin: CGFloat = ReadingStyle.componentSpacing
    static let ruleWidth = PostRowMetrics.bilingualBarWidth
    static let ruleInset: CGFloat = ReadingStyle.cardInset
    static let mediaMaximumHeight: CGFloat = 420
    static let cardImageMaximumHeight: CGFloat = 300
    static let choiceImageMaximumHeight: CGFloat = 240
    /// Ink strengths: secondary text, a stale-cache note, rules and outlines, and a code fill.
    static let secondaryInk: Double = 0.72
    static let noteInk: Double = 0.8
    static let ruleInk: Double = 0.28
    static let codeFill: Double = 0.08
  }

  let snapshot: PostImageSnapshot
  let assets: PostImageAssets
  let width: CGFloat
  let options: PostImageRenderOptions
  let qrCode: CGImage?
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.dynamicTypeSize) private var dynamicType
  @Environment(\.locale) private var locale
  @Environment(\.readingDisplay.lineHeight) private var readingLineHeight
  @ScaledMetric(relativeTo: .body) private var bodySize: CGFloat = 17

  private var resolvedDark: Bool {
    switch options.style {
    case .system: colorScheme == .dark
    case .light, .paper: false
    case .dark: true
    }
  }
  private var ink: Color {
    switch options.style {
    case .paper: Color(red: 0.122, green: 0.114, blue: 0.102)
    case .system, .light, .dark: resolvedDark ? .white : .black
    }
  }
  private var canvasBackground: Color {
    switch options.style {
    case .paper: Color(red: 0.98, green: 0.965, blue: 0.933)
    case .system, .light, .dark: resolvedDark ? Color(red: 0.06, green: 0.07, blue: 0.085) : .white
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: Metrics.sectionSpacing) {
      if let name = snapshot.repostedBy {
        Label("\(name) reposted", systemImage: "arrow.2.squarepath").font(.caption)
          .opacity(Metrics.secondaryInk)
      }
      content(snapshot.post, level: 0)
      if let quote = snapshot.quote {
        VStack(alignment: .leading, spacing: ReadingStyle.groupGap) {
          Label("Quoted post", systemImage: "quote.bubble").font(.headline)
          content(quote, level: 1)
        }.frame(maxWidth: .infinity, alignment: .leading).padding(Metrics.quoteInset)
          .overlay {
            RoundedRectangle(cornerRadius: ReadingStyle.cardRadius)
              .stroke(ink.opacity(Metrics.ruleInk))
          }
      }
      Divider()
      footer
      if assets.hasStaleImages {
        Text("Some images are from the offline cache.").font(.caption).opacity(Metrics.noteInk)
      }
    }
    .foregroundStyle(ink).padding(Metrics.margin).frame(width: width, alignment: .leading)
    .background(canvasBackground)
    .fixedSize(horizontal: false, vertical: true)
  }

  @ViewBuilder private var footer: some View {
    if let qrCode, options.showsQRCode {
      let layout =
        dynamicType.isAccessibilitySize
        ? AnyLayout(VStackLayout(alignment: .leading, spacing: ReadingStyle.columnSpacing))
        : AnyLayout(HStackLayout(alignment: .center, spacing: ReadingStyle.cardInset))
      layout {
        VStack(alignment: .leading, spacing: ReadingStyle.inlineGap) {
          Text(verbatim: "Roost").font(.caption.weight(.semibold))
          Text("Scan to open post on X").font(.caption2).opacity(Metrics.secondaryInk)
          if let url = snapshot.canonicalURL {
            Text(url.absoluteString).font(.caption2).opacity(Metrics.secondaryInk)
              .textSelection(.disabled)
              .fixedSize(horizontal: false, vertical: true)
          }
        }
        Spacer(minLength: ReadingStyle.columnSpacing)
        // A white quiet zone, so the code scans on a dark or paper poster.
        Image(decorative: qrCode, scale: 1)
          .interpolation(.none)
          .resizable()
          .scaledToFit()
          .frame(width: Metrics.qrCode, height: Metrics.qrCode)
          .padding(Metrics.qrCodeMargin)
          .background(Color.white, in: RoundedRectangle(cornerRadius: ReadingStyle.badgeRadius))
      }
    } else {
      Text(verbatim: "Roost")
        .font(.caption)
    }
  }

  @ViewBuilder private func content(_ value: PostImageContent, level: Int) -> some View {
    if value.available {
      if let author = value.author, author.available, author.hasIdentityDetails {
        let headerLayout =
          dynamicType.isAccessibilitySize
          ? AnyLayout(VStackLayout(alignment: .leading, spacing: ReadingStyle.componentSpacing))
          : AnyLayout(HStackLayout(alignment: .center, spacing: ReadingStyle.cardInset))
        headerLayout {
          avatar(level)
          VStack(alignment: .leading, spacing: ReadingStyle.lineGap) {
            Text(author.name).font(.headline)
              .fixedSize(horizontal: false, vertical: true)
            if let username = author.username {
              Text("@\(username)").font(.subheadline).opacity(Metrics.secondaryInk)
                .fixedSize(horizontal: false, vertical: true)
            }
          }
        }
      } else {
        if let name = value.fallbackAuthor { Text(name).font(.headline) }
        Text("Author details unavailable").font(.caption)
      }
      let bodyWidth = max(
        1, width - 2 * Metrics.margin - (level > 0 ? 2 * Metrics.quoteInset : 0))
      if let text = value.text {
        PostBodyTextView(
          text: text,
          script: TextScript(text),
          width: bodyWidth,
          fontSize: bodySize,
          lineHeight: readingLineHeight,
          selectable: false,
          interactive: false,
          accessibilityIdentifier: level == 0 ? "post-image-body" : "post-image-quote-body",
          explicitInkColor: ink,
          explicitLinkColor: ink)
      } else {
        Text("Post text unavailable").font(.caption)
      }
      if options.includesTranslation, let translation = value.translation {
        let translatedAttr = AttributedString(translation.text)
        VStack(alignment: .leading, spacing: ReadingStyle.componentSpacing) {
          Text(translationHeader(translation)).font(.caption).opacity(Metrics.secondaryInk)
          PostBodyTextView(
            text: translatedAttr,
            script: TextScript(translatedAttr),
            width: max(1, bodyWidth - Metrics.ruleInset),
            fontSize: bodySize,
            lineHeight: readingLineHeight,
            selectable: false,
            interactive: false,
            accessibilityIdentifier: "post-image-translation",
            explicitInkColor: ink,
            explicitLinkColor: ink)
        }
        .padding(.leading, Metrics.ruleInset)
        .overlay(alignment: .leading) {
          Capsule().fill(ink.opacity(Metrics.ruleInk)).frame(width: Metrics.ruleWidth)
        }
      }
      if let date = value.createdAt {
        ReadingDate(date: date, exact: true, includesTime: true).font(.caption)
          .opacity(Metrics.secondaryInk)
      }
      ForEach(value.media.indices, id: \.self) { index in
        VStack(alignment: .leading, spacing: ReadingStyle.componentSpacing) {
          bitmap(.media(level, index), maximumHeight: Metrics.mediaMaximumHeight)
          switch value.media[index].kind {
          case .video: Label("Video · Static preview", systemImage: "play.rectangle")
          case .animatedGIF: Label("GIF · Static preview", systemImage: "play.rectangle")
          case .image: EmptyView()
          case .unknown: Text("Unsupported media preview")
          }
          if let alt = value.media[index].alt, !alt.isEmpty {
            Text(alt).font(.caption).fixedSize(horizontal: false, vertical: true)
          }
        }
      }
      if let warning = value.hiddenMediaWarning {
        Label(
          warning.title ?? String(localized: "Media hidden by a content warning"),
          systemImage: "eye.slash"
        ).font(.caption).opacity(Metrics.secondaryInk)
      }
      if let card = value.card { cardContent(card, level: level) }
      if let article = value.article { articleContent(article) }
      if value.incomplete { Text("Quoted post details are incomplete.").font(.caption) }
      if value.deeperQuote {
        Text("Further quoted content is not included in this image.").font(.caption)
      }
    } else {
      Text(level == 0 ? "This post is unavailable" : "Quoted post unavailable")
        .font(.body)
    }
    if !(level == 0 && options.showsQRCode && qrCode != nil),
      let id = value.id, let url = CanonicalLink.post(id, username: value.author?.username)
    {
      Text(url.absoluteString).font(.caption).textSelection(.disabled)
        .fixedSize(horizontal: false, vertical: true)
    }
  }

  private func translationHeader(_ translation: PostImageTranslation) -> LocalizedStringKey {
    let language = translation.sourceLanguage.flatMap {
      locale.localizedString(forLanguageCode: $0)
    }
    if let provider = translation.providerName, !provider.isEmpty {
      if let language { return "Translated from \(language) by \(provider)" }
      return "Translated by \(provider)"
    }
    if let language { return "Translated from \(language) by X" }
    return "Translated by X"
  }

  @ViewBuilder private func articleContent(_ article: ArticlePreview) -> some View {
    if let body = article.body, !body.blocks.isEmpty {
      VStack(alignment: .leading, spacing: ReadingStyle.columnSpacing) {
        Label("Article", systemImage: "doc.richtext").font(.caption)
        if let title = article.title {
          Text(title).font(.headline).fixedSize(horizontal: false, vertical: true)
        }
        ForEach(body.blocks) { block in
          articleBlockView(block)
        }
      }
    } else {
      VStack(alignment: .leading, spacing: ReadingStyle.componentSpacing) {
        Label("Article preview only", systemImage: "doc.richtext").font(.caption)
        if let title = article.title { Text(title).font(.headline) }
        if let preview = article.preview { Text(preview).font(.body) }
      }
    }
  }

  @ViewBuilder private func articleBlockView(_ block: ArticleBlock) -> some View {
    let rendered = Text(TextRenderer.render(block.text).attributedString())
      .lineLimit(nil).fixedSize(horizontal: false, vertical: true)
    switch block.kind {
    case .heading:
      rendered.font(block.headingLevel == 1 ? .title3.bold() : .headline)
    case .bullet, .numbered:
      HStack(alignment: .firstTextBaseline, spacing: ReadingStyle.columnSpacing) {
        Text(block.kind == .bullet ? "•" : String(block.ordinal ?? 1) + ".").monospacedDigit()
        rendered
      }.font(.body)
    case .quote:
      rendered.font(.body).padding(.leading, Metrics.ruleInset).overlay(alignment: .leading) {
        Capsule().fill(ink.opacity(Metrics.ruleInk)).frame(width: Metrics.ruleWidth)
      }
    case .code:
      rendered.font(.body.monospaced()).padding(ReadingStyle.columnSpacing)
        .background(
          ink.opacity(Metrics.codeFill),
          in: RoundedRectangle(cornerRadius: ReadingStyle.badgeRadius))
    case .media, .unsupported:
      if !block.text.rawText.isEmpty { rendered.font(.body) }
    case .paragraph:
      rendered.font(.body)
    }
  }

  @ViewBuilder private func avatar(_ level: Int) -> some View {
    if case .image(let image, _) = assets.values[.avatar(level)] {
      Image(decorative: image, scale: 1).resizable().scaledToFill()
        .frame(width: Metrics.avatar, height: Metrics.avatar).clipShape(Circle())
    } else {
      Image(systemName: "person.crop.circle.fill").resizable().scaledToFit()
        .opacity(Metrics.secondaryInk).frame(width: Metrics.avatar, height: Metrics.avatar)
    }
  }
  @ViewBuilder private func bitmap(_ key: PostImageAssetKey, maximumHeight: CGFloat) -> some View {
    if case .image(let image, _) = assets.values[key] {
      Image(decorative: image, scale: 1).resizable().scaledToFit()
        .clipShape(RoundedRectangle(cornerRadius: ReadingStyle.mediaRadius))
        .frame(maxWidth: .infinity, maxHeight: maximumHeight, alignment: .leading)
    } else {
      Label("Preview image unavailable", systemImage: "photo.badge.exclamationmark")
        .font(.caption).padding(.vertical, ReadingStyle.cardInset)
    }
  }
  @ViewBuilder private func cardContent(_ card: PostCard, level: Int) -> some View {
    VStack(alignment: .leading, spacing: ReadingStyle.columnSpacing) {
      if let poll = card.poll {
        Label("Poll · Static preview", systemImage: "chart.bar").font(.caption)
        ForEach(poll.choices.indices, id: \.self) { index in
          VStack(alignment: .leading, spacing: ReadingStyle.inlineGap) {
            Text(poll.choices[index].label).font(.body)
            if poll.choices[index].image != nil {
              bitmap(.choice(level, index), maximumHeight: Metrics.choiceImageMaximumHeight)
            }
          }
        }
      } else {
        Label("Link preview", systemImage: "link").font(.caption)
        if let title = card.title { Text(title).font(.headline) }
        if let summary = card.summary { Text(summary).font(.body) }
        if card.image != nil { bitmap(.card(level), maximumHeight: Metrics.cardImageMaximumHeight) }
        Text(verbatim: PostCardGeometry.displayHost(card, url: card.url)).font(.caption)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
  }
}

@MainActor enum PostImageRenderer {
  static func render(
    _ snapshot: PostImageSnapshot, assets: PostImageAssets, limits: PostImageExportLimits,
    colorScheme: ColorScheme, dynamicType: DynamicTypeSize, locale: Locale,
    layoutDirection: LayoutDirection, options: PostImageRenderOptions = .init()
  ) throws -> CGImage {
    try Task.checkCancellation()
    guard
      snapshot.characterCount(includesTranslation: options.includesTranslation)
        <= limits.maximumCharacters
    else {
      throw PostImageExportFailure.tooMuchContent
    }
    try limits.validate(size: CGSize(width: limits.width, height: 1))
    let resolvedScheme: ColorScheme =
      switch options.style {
      case .system: colorScheme
      case .light, .paper: .light
      case .dark: .dark
      }
    let qrCode =
      options.showsQRCode
      ? snapshot.canonicalURL.flatMap { PostImageQRCodeGenerator.make(url: $0) } : nil
    let canvas = PostImageCanvas(
      snapshot: snapshot, assets: assets, width: limits.width, options: options, qrCode: qrCode
    )
    .environment(\.colorScheme, resolvedScheme).environment(\.dynamicTypeSize, dynamicType)
    .environment(\.locale, locale).environment(\.layoutDirection, layoutDirection)
    let renderer = ImageRenderer(content: canvas)
    renderer.proposedSize = ProposedViewSize(width: limits.width, height: nil)
    renderer.scale = limits.scale
    renderer.isOpaque = true
    var measured: CGSize?
    // Measure before requesting cgImage: reject excessive content before allocating pixels.
    renderer.render { size, _ in measured = size }
    guard let measured else { throw PostImageExportFailure.renderingFailed }
    try limits.validate(size: measured)
    try Task.checkCancellation()
    guard let image = renderer.cgImage else { throw PostImageExportFailure.renderingFailed }
    guard image.width > 0, image.height > 0, image.width <= limits.maximumDimension,
      image.height <= limits.maximumDimension,
      image.width <= limits.maximumPixels / image.height
    else { throw PostImageExportFailure.tooMuchContent }
    try Task.checkCancellation()
    return image
  }
  @concurrent static func encode(_ image: CGImage, maximumBytes: Int) async throws -> Data {
    try Task.checkCancellation()
    let bytes = NSMutableData()
    guard
      let output = CGImageDestinationCreateWithData(
        bytes, UTType.png.identifier as CFString, 1, nil)
    else { throw PostImageExportFailure.encodingFailed }
    CGImageDestinationAddImage(output, image, nil)
    guard CGImageDestinationFinalize(output), bytes.length > 0, bytes.length <= maximumBytes else {
      throw PostImageExportFailure.encodingFailed
    }
    try Task.checkCancellation()
    return bytes as Data
  }
}
