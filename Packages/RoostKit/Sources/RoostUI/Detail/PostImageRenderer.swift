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
struct PostImageCanvas: View {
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
    VStack(alignment: .leading, spacing: 20) {
      if let name = snapshot.repostedBy {
        Label("\(name) reposted", systemImage: "arrow.2.squarepath").font(.caption)
          .opacity(0.75)
      }
      content(snapshot.post, level: 0)
      if let quote = snapshot.quote {
        VStack(alignment: .leading, spacing: 16) {
          Label("Quoted post", systemImage: "quote.bubble").font(.headline)
          content(quote, level: 1)
        }.frame(maxWidth: .infinity, alignment: .leading).padding(16)
          .overlay {
            RoundedRectangle(cornerRadius: ReadingStyle.cardRadius).stroke(ink.opacity(0.25))
          }
      }
      Divider()
      footer
      if assets.hasStaleImages {
        Text("Some images are from the offline cache.").font(.caption).opacity(0.8)
      }
    }
    .foregroundStyle(ink).padding(24).frame(width: width, alignment: .leading)
    .background(canvasBackground)
    .fixedSize(horizontal: false, vertical: true)
  }

  @ViewBuilder private var footer: some View {
    if let qrCode, options.showsQRCode {
      let layout =
        dynamicType.isAccessibilitySize
        ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
        : AnyLayout(HStackLayout(alignment: .center, spacing: 14))
      layout {
        VStack(alignment: .leading, spacing: 4) {
          Text(verbatim: "Roost").font(.caption.weight(.semibold))
          Text("Scan to open post on X").font(.caption2).opacity(0.72)
          if let url = snapshot.canonicalURL {
            Text(url.absoluteString).font(.caption2).opacity(0.72).textSelection(.disabled)
              .fixedSize(horizontal: false, vertical: true)
          }
        }
        Spacer(minLength: 8)
        Image(decorative: qrCode, scale: 1)
          .interpolation(.none)
          .resizable()
          .scaledToFit()
          .frame(width: 72, height: 72)
          .padding(6)
          .background(Color.white, in: RoundedRectangle(cornerRadius: 8))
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
          ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
          : AnyLayout(HStackLayout(alignment: .center, spacing: 12))
        headerLayout {
          avatar(level)
          VStack(alignment: .leading, spacing: 2) {
            Text(author.name).font(.headline)
              .fixedSize(horizontal: false, vertical: true)
            if let username = author.username {
              Text("@\(username)").font(.subheadline).opacity(0.72)
                .fixedSize(horizontal: false, vertical: true)
            }
          }
        }
      } else {
        if let name = value.fallbackAuthor { Text(name).font(.headline) }
        Text("Author details unavailable").font(.caption)
      }
      let bodyWidth = max(1, width - 48 - (level > 0 ? 32 : 0))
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
        VStack(alignment: .leading, spacing: 6) {
          Text(translationHeader(translation)).font(.caption).opacity(0.72)
          PostBodyTextView(
            text: translatedAttr,
            script: TextScript(translatedAttr),
            width: max(1, bodyWidth - 12),
            fontSize: bodySize,
            lineHeight: readingLineHeight,
            selectable: false,
            interactive: false,
            accessibilityIdentifier: "post-image-translation",
            explicitInkColor: ink,
            explicitLinkColor: ink)
        }
        .padding(.leading, 12)
        .overlay(alignment: .leading) {
          Rectangle().fill(ink.opacity(0.28)).frame(width: 3)
        }
      }
      if let date = value.createdAt {
        ReadingDate(date: date, exact: true, includesTime: true).font(.caption).opacity(0.75)
      }
      ForEach(value.media.indices, id: \.self) { index in
        VStack(alignment: .leading, spacing: 6) {
          bitmap(.media(level, index), maximumHeight: 420)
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
        ).font(.caption).foregroundStyle(.secondary)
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
      VStack(alignment: .leading, spacing: 8) {
        Label("Article", systemImage: "doc.richtext").font(.caption)
        if let title = article.title {
          Text(title).font(.headline).fixedSize(horizontal: false, vertical: true)
        }
        ForEach(body.blocks) { block in
          articleBlockView(block)
        }
      }
    } else {
      VStack(alignment: .leading, spacing: 6) {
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
      HStack(alignment: .firstTextBaseline, spacing: 8) {
        Text(block.kind == .bullet ? "•" : String(block.ordinal ?? 1) + ".").monospacedDigit()
        rendered
      }.font(.body)
    case .quote:
      rendered.font(.body).padding(.leading, 12).overlay(alignment: .leading) {
        Rectangle().fill(ink.opacity(0.3)).frame(width: 3)
      }
    case .code:
      rendered.font(.body.monospaced()).padding(8)
        .background(ink.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    case .media, .unsupported:
      if !block.text.rawText.isEmpty { rendered.font(.body) }
    case .paragraph:
      rendered.font(.body)
    }
  }

  @ViewBuilder private func avatar(_ level: Int) -> some View {
    if case .image(let image, _) = assets.values[.avatar(level)] {
      Image(decorative: image, scale: 1).resizable().scaledToFill()
        .frame(width: 48, height: 48).clipShape(Circle())
    } else {
      Image(systemName: "person.crop.circle.fill").resizable().scaledToFit()
        .foregroundStyle(.secondary).frame(width: 48, height: 48)
    }
  }
  @ViewBuilder private func bitmap(_ key: PostImageAssetKey, maximumHeight: CGFloat) -> some View {
    if case .image(let image, _) = assets.values[key] {
      Image(decorative: image, scale: 1).resizable().scaledToFit()
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .frame(maxWidth: .infinity, maxHeight: maximumHeight, alignment: .leading)
    } else {
      Label("Preview image unavailable", systemImage: "photo.badge.exclamationmark")
        .font(.caption).padding(.vertical, 12)
    }
  }
  @ViewBuilder private func cardContent(_ card: PostCard, level: Int) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      if let poll = card.poll {
        Label("Poll · Static preview", systemImage: "chart.bar").font(.caption)
        ForEach(poll.choices.indices, id: \.self) { index in
          VStack(alignment: .leading, spacing: 4) {
            Text(poll.choices[index].label).font(.body)
            if poll.choices[index].image != nil {
              bitmap(.choice(level, index), maximumHeight: 240)
            }
          }
        }
      } else {
        Label("Link preview", systemImage: "link").font(.caption)
        if let title = card.title { Text(title).font(.headline) }
        if let summary = card.summary { Text(summary).font(.body) }
        if card.image != nil { bitmap(.card(level), maximumHeight: 300) }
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
