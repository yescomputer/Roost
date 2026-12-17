import Foundation
import RoostDomain
import RoostIdentity
import RoostText
import SwiftUI

/// Renders an Article preview in a timeline row (`expanded == false`) or a summary-only /
/// unavailable Article in post detail (`expanded == true`, where `article.body == nil`).
/// Expanded Articles with a body are split into header, per-paragraph, and tail list items.
struct ArticleReadingView: View {
  let article: ArticlePreview
  let expanded: Bool

  var body: some View {
    VStack(alignment: .leading, spacing: expanded ? 10 : 4) {
      Label("Article", systemImage: "doc.richtext").font(.caption).foregroundStyle(.secondary)
      if let title = article.title {
        Text(title).font(expanded ? .title2.bold() : .headline)
      }
      if let summary = article.preview {
        Text(summary).font(.subheadline).lineLimit(expanded ? nil : 3)
      }
      if expanded {
        Text(bodyStatus)
          .font(.callout).foregroundStyle(.secondary)
        FlowLayout(spacing: 12, lineSpacing: 4) {
          if let date = article.fetchedAt { ReadingTimestamp(date: date) }
          if let url = Self.articleURL(for: article.id) {
            Link(destination: url) {
              Text("Read article on X").font(.caption).overhangingTarget()
            }
            .accessibilityIdentifier("article-official-link")
          }
        }
      }
    }
    .textSelection(.enabled)
    .padding(expanded ? 0 : 10)
    .frame(maxWidth: .infinity, alignment: .leading)
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("article-reading")
  }

  private var bodyStatus: LocalizedStringKey {
    article.readingStatus == .unavailable
      ? "The article body could not be read." : "Article summary only."
  }

  static func articleURL(for articleID: String) -> URL? {
    var parts = URLComponents()
    parts.scheme = "https"
    parts.host = "x.com"
    parts.path = "/i/article/" + articleID
    guard let url = parts.url, url.pathComponents == ["/", "i", "article", articleID] else {
      return nil
    }
    return url
  }
}

/// Header portion of a split expanded Article (label, title, optional cover media), rendered at
/// the bottom of the focal post's header cell before individual paragraph block items.
struct ArticleHeaderView<MediaView: View>: View {
  let article: ArticlePreview
  let cover: Media?
  @ViewBuilder let mediaView: (Media) -> MediaView

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      Label("Article", systemImage: "doc.richtext").font(.caption).foregroundStyle(.secondary)
      if let title = article.title {
        Text(title).font(.title2.bold())
      }
      if let cover { mediaView(cover) }
    }
    .textSelection(.enabled)
    .frame(maxWidth: .infinity, alignment: .leading)
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("article-reading")
  }
}

/// One block (paragraph, heading, list item, quote, code, or media/embedded post) of a split
/// expanded Article, hosted as its own cell in the reading list.
struct ArticleBlockRowView<MediaView: View>: View {
  let block: ArticleBlock
  let rendered: RenderedArticleBlockText
  @ViewBuilder let mediaView: (Media) -> MediaView
  @Environment(\.readingDisplay.typography) private var typography

  var body: some View {
    VStack(alignment: .leading, spacing: ReadingStyle.columnSpacing) {
      if block.kind != .media || (block.media.isEmpty && block.embeddedPost == nil) {
        ArticleBlockText(
          kind: block.kind,
          ordinal: block.ordinal,
          headingLevel: block.headingLevel,
          rendered: rendered,
          typography: typography
        )
        .equatable()
      }
      ForEach(block.media) { mediaView($0) }
      if let embeddedPost = block.embeddedPost {
        ArticleEmbeddedPostLink(post: embeddedPost)
      }
      ReadingSourcesView(sources: block.sources)
      if block.kind == .unsupported
        || (block.kind == .media && block.media.isEmpty && block.embeddedPost == nil)
      {
        Text("Some article content is unavailable.").font(.caption).foregroundStyle(.secondary)
      }
    }
    .textSelection(.enabled)
    .frame(maxWidth: .infinity, alignment: .leading)
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("article-block-" + block.id)
  }
}

/// Trailing Article metadata (incomplete notice, last-read timestamp, X link) rendered at the top
/// of the focal post's tail cell after the final paragraph block.
struct ArticleFooterView: View {
  let article: ArticlePreview

  static func hasContent(for article: ArticlePreview) -> Bool {
    article.readingStatus == .incomplete || article.fetchedAt != nil
      || ArticleReadingView.articleURL(for: article.id) != nil
  }

  var body: some View {
    if Self.hasContent(for: article) {
      VStack(alignment: .leading, spacing: 8) {
        if article.readingStatus == .incomplete {
          Text("Some article content is unavailable.").foregroundStyle(.secondary)
        }
        // When it was read and where to read it on X share one line, wrapping if they must.
        FlowLayout(spacing: 12, lineSpacing: 4) {
          if let date = article.fetchedAt { ReadingTimestamp(date: date) }
          if let url = ArticleReadingView.articleURL(for: article.id) {
            Link(destination: url) {
              Text("Read article on X").font(.caption).overhangingTarget()
            }
            .accessibilityIdentifier("article-official-link")
          }
        }
      }
      .textSelection(.enabled)
      .frame(maxWidth: .infinity, alignment: .leading)
    }
  }
}

/// Provides the article text-size picker and outline navigation items on the enclosing page's
/// navigation bar (since `.toolbar` inside a `UIHostingConfiguration` cell does not propagate to
/// the navigation stack).
struct ArticleReadingPageToolbar: ViewModifier {
  let article: ArticlePreview?
  let scrollScope: ArticleScrollScope?
  let navigation: ArticleNavigation?
  @Environment(\.readingServices.preferences) private var preferences
  @State private var renderCacheBox = LazyStateBox<ArticleBlockRenderCache>()

  func body(content: Content) -> some View {
    content.toolbar {
      if let article, article.body != nil, let preferences, preferences.canWrite(.textSize) {
        ToolbarItem(placement: .primaryAction) {
          Menu {
            Picker(
              preferenceTitle(.textSize),
              selection: Binding(
                get: { preferences.textSize },
                set: { preferences.set(.textSize, value: $0.rawValue) })
            ) {
              ForEach(ReadingTextSize.allCases, id: \.self) { size in
                Text(preferenceValue(.textSize, size.rawValue))
                  .tag(size)
                  .accessibilityIdentifier("article-text-size-" + size.rawValue)
              }
            }
          } label: {
            Label(preferenceTitle(.textSize), systemImage: "textformat.size")
          }
          .accessibilityIdentifier("article-text-size")
        }
      }
      if let article, article.body != nil, let scrollScope, let navigation {
        ToolbarItem(placement: .primaryAction) {
          let headings = renderCacheBox.value.outline(for: article).headings
          let makeAnchor: (ArticleScrollTarget) -> ArticleScrollAnchor = {
            ArticleScrollAnchor(scope: scrollScope, target: $0)
          }
          if headings.isEmpty {
            Button("Article beginning", systemImage: "arrow.up.to.line") {
              navigation.scroll(makeAnchor(.beginning(article: article.id)))
            }.accessibilityIdentifier("article-beginning")
          } else {
            Menu {
              Button("Article beginning") {
                navigation.scroll(makeAnchor(.beginning(article: article.id)))
              }.accessibilityIdentifier("article-beginning")
              ForEach(headings) { heading in
                Button(heading.title) { navigation.scroll(makeAnchor(heading.id)) }
                  .accessibilityIdentifier("article-heading-" + heading.blockID)
              }
            } label: {
              Label("Article contents", systemImage: "list.bullet.indent")
            }.accessibilityIdentifier("article-contents")
          }
        }
      }
    }
  }
}

nonisolated struct RenderedArticleBlockText: Equatable, Sendable {
  let attributed: AttributedString
  let cjk: Bool
}

@MainActor final class ArticleBlockRenderCache: LazyStateInitializable {
  private struct CachedBlock {
    let document: TextDocument
    let rendered: RenderedArticleBlockText
  }

  private struct CachedOutline {
    let articleID: String
    let blocks: [ArticleBlock]
    let outline: ArticleOutline
  }

  private let renderDocument: (TextDocument) -> AttributedString
  private let detectCJK: (String) -> Bool
  private let buildOutline: (ArticlePreview) -> ArticleOutline
  private var articleID: String?
  private var blocks: [String: CachedBlock] = [:]
  private var cachedOutline: CachedOutline?

  convenience init() {
    self.init(
      renderDocument: { TextRenderer.render($0).attributedString() },
      detectCJK: { ReadingLineHeight.isCJKDominant($0.prefix(400)) },
      buildOutline: { ArticleOutline($0) })
  }

  init(
    renderDocument: @escaping (TextDocument) -> AttributedString,
    detectCJK: @escaping (String) -> Bool,
    buildOutline: @escaping (ArticlePreview) -> ArticleOutline = { ArticleOutline($0) }
  ) {
    self.renderDocument = renderDocument
    self.detectCJK = detectCJK
    self.buildOutline = buildOutline
  }

  func prepare(for article: ArticlePreview) {
    if articleID != article.id {
      articleID = article.id
      blocks.removeAll(keepingCapacity: true)
    }
    if let currentBlocks = article.body?.blocks, blocks.count > currentBlocks.count * 2 {
      let activeIDs = Set(currentBlocks.map(\.id))
      blocks = blocks.filter { activeIDs.contains($0.key) }
    }
  }

  func renderedText(for block: ArticleBlock, articleID: String) -> RenderedArticleBlockText {
    if self.articleID != articleID {
      self.articleID = articleID
      blocks.removeAll(keepingCapacity: true)
    }
    if let cached = blocks[block.id], cached.document == block.text {
      return cached.rendered
    }
    let rendered = RenderedArticleBlockText(
      attributed: renderDocument(block.text),
      cjk: detectCJK(block.text.rawText))
    blocks[block.id] = CachedBlock(document: block.text, rendered: rendered)
    return rendered
  }

  func outline(for article: ArticlePreview) -> ArticleOutline {
    let currentBlocks = article.body?.blocks ?? []
    if let cachedOutline, cachedOutline.articleID == article.id,
      cachedOutline.blocks == currentBlocks
    {
      return cachedOutline.outline
    }
    let outline = buildOutline(article)
    cachedOutline = CachedOutline(articleID: article.id, blocks: currentBlocks, outline: outline)
    return outline
  }
}

/// Renders one article block from pre-parsed text so unrelated parent updates skip re-parsing and
/// SwiftUI can short-circuit unchanged blocks via `Equatable`.
private struct ArticleBlockText: View, Equatable {
  let kind: ArticleBlock.Kind
  let ordinal: Int?
  let headingLevel: Int?
  let rendered: RenderedArticleBlockText
  let typography: ReadingTypography

  var body: some View {
    let text = Text(rendered.attributed).fixedSize(horizontal: false, vertical: true)
    switch kind {
    case .heading:
      text.font(headingLevel == 1 ? .title2.bold() : .title3.bold())
    case .bullet, .numbered:
      HStack(alignment: .firstTextBaseline, spacing: 10) {
        Text(kind == .bullet ? "•" : String(ordinal ?? 1) + ".").monospacedDigit()
        text
      }.font(typography.detail)
        .readingLineSpacing(cjk: rendered.cjk, size: typography.detailSize, article: true)
    case .quote:
      text.font(typography.detail)
        .readingLineSpacing(cjk: rendered.cjk, size: typography.detailSize, article: true)
        .padding(.leading, 12).overlay(alignment: .leading) {
          Rectangle().fill(.secondary).frame(width: 3)
        }
    case .code:
      text.font(.body.monospaced()).padding(8).background(.quaternary)
    default:
      text.font(typography.detail)
        .readingLineSpacing(cjk: rendered.cjk, size: typography.detailSize, article: true)
    }
  }
}

struct CommunityNoteReadingView: View {
  let reading: CommunityNoteReading
  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      switch reading {
      case .provided(let context):
        // The note's own title is the card's heading, as on X; its sources are links in the
        // text they were cited from.
        Label(context.title, systemImage: "checkmark.bubble").font(.subheadline.bold())
        let linked = Self.linkedText(context)
        Text(linked.text).textSelection(.enabled)
        if !linked.unmatched.isEmpty {
          ReadingSourcesView(sources: linked.unmatched)
        }
        if let explanation = context.explanation {
          Text(explanation).font(.caption).foregroundStyle(.secondary)
        }
        Text(
          verbatim: String(
            localized:
              "Last read: \(ReadingDateFormat.absolute(context.fetchedAt, includesTime: true))")
            + " · "
            + String(
              localized: "Notes can change. Refresh this post to read the latest available context."
            )
        )
        .font(.caption).foregroundStyle(.secondary)
      case .unavailable:
        Label("Community Notes", systemImage: "checkmark.bubble").font(.subheadline.bold())
        Text("Community Notes context could not be read.").foregroundStyle(.secondary)
      }
    }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
      .background(.quaternary, in: RoundedRectangle(cornerRadius: ReadingStyle.cardRadius))
      .accessibilityElement(children: .contain)
      .accessibilityIdentifier("community-note-reading")
  }

  /// The note's text with each source linked where the text cites it. A source whose words
  /// cannot be found in the text is returned to be listed below it.
  static func linkedText(_ context: CommunityNoteContext) -> (
    text: AttributedString, unmatched: [ReadingSource]
  ) {
    var text = AttributedString(context.text)
    var unmatched: [ReadingSource] = []
    var searchFrom = text.startIndex
    for source in context.sources {
      guard !source.label.isEmpty,
        let range = text[searchFrom...].range(of: source.label)
      else {
        unmatched.append(source)
        continue
      }
      text[range].link = source.url
      searchFrom = range.upperBound
    }
    return (text, unmatched)
  }
}

private struct ReadingTimestamp: View {
  let date: Date
  var body: some View {
    Text("Last read: \(ReadingDateFormat.absolute(date, includesTime: true))")
      .font(.caption).foregroundStyle(.secondary)
  }
}

private struct ArticleEmbeddedPostLink: View {
  let post: PostIdentity
  @Environment(\.openRoute) private var openRoute

  var body: some View {
    if let openRoute {
      Button {
        openRoute.open(.post(post))
      } label: {
        rowLabel
      }
      .buttonStyle(.plain)
      .pointerHighlight()
      .accessibilityIdentifier("article-embedded-post-" + post.postID)
    } else if let url = postURL {
      Link(destination: url) {
        rowLabel
      }
      .buttonStyle(.plain)
      .accessibilityIdentifier("article-embedded-post-" + post.postID)
    }
  }

  private var rowLabel: some View {
    HStack(spacing: ReadingStyle.columnSpacing) {
      Image(systemName: "quote.bubble")
        .foregroundStyle(.secondary)
      Text("View embedded post")
        .foregroundStyle(.tint)
      Spacer(minLength: 0)
      Image(systemName: "chevron.right")
        .font(.footnote.weight(.semibold))
        .foregroundStyle(.tertiary)
    }
    .frame(maxWidth: .infinity, minHeight: ReadingStyle.minimumTap, alignment: .leading)
    .readingCard()
    .contentShape(Rectangle())
  }

  private var postURL: URL? {
    var parts = URLComponents()
    parts.scheme = "https"
    parts.host = "x.com"
    parts.path = "/i/status/" + post.postID
    return parts.url
  }
}

private struct ReadingSourcesView: View {
  let sources: [ReadingSource]
  @Environment(\.openRoute) private var openRoute

  var body: some View {
    ForEach(sources.enumerated(), id: \.offset) { index, source in
      if let openRoute, case .route(.post(let postID, let media)) = LinkResolver.resolve(source.url)
      {
        Button {
          openRoute.open(.post(postID, media: media))
        } label: {
          sourceLabel(index: index, source: source)
        }
        .buttonStyle(.plain)
        .foregroundStyle(.tint)
        .accessibilityIdentifier("reading-source-" + String(index))
      } else {
        Link(destination: source.url) {
          sourceLabel(index: index, source: source)
        }.accessibilityIdentifier("reading-source-" + String(index))
      }
    }
  }

  private func sourceLabel(index: Int, source: ReadingSource) -> some View {
    VStack(alignment: .leading, spacing: 2) {
      Text("Source \(index + 1): \(source.label)")
      if let host = source.url.host { Text(host).font(.caption).foregroundStyle(.secondary) }
    }.frame(maxWidth: .infinity, minHeight: ReadingStyle.minimumTap, alignment: .leading)
      .contentShape(Rectangle())
  }
}
