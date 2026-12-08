import Foundation
import RoostDomain
import RoostIdentity
import RoostText
import SwiftUI

struct ArticleReadingView<MediaView: View>: View {
  let article: ArticlePreview
  let expanded: Bool
  let scrollScope: ArticleScrollScope
  @ViewBuilder let mediaView: (Media) -> MediaView
  @Environment(\.readingDisplay.typography) private var typography
  @Environment(\.readingServices.preferences) private var preferences
  @Environment(\.articleNavigation) private var navigation

  var body: some View {
    VStack(alignment: .leading, spacing: expanded ? 16 : 4) {
      Label("Article", systemImage: "doc.richtext").font(.caption).foregroundStyle(.secondary)
        .id(anchor(.beginning(article: article.id)))
      if let title = article.title {
        Text(title).font(expanded ? .title2.bold() : .headline)

      }
      if expanded, let body = article.body {
        let contentSpace = navigation?.contentCoordinateSpace
        if let cover = body.cover { mediaView(cover) }
        ForEach(body.blocks) { block in
          VStack(alignment: .leading, spacing: ReadingStyle.columnSpacing) {
            if block.kind != .media || (block.media.isEmpty && block.embeddedPost == nil) {
              blockText(block)
            }
            ForEach(block.media) { mediaView($0) }
            if let embeddedPost = block.embeddedPost {
              ArticleEmbeddedPostLink(post: embeddedPost)
            }
            ReadingSourcesView(sources: block.sources)
            if block.kind == .unsupported
              || (block.kind == .media && block.media.isEmpty && block.embeddedPost == nil)
            {
              Text("Some article content is unavailable.").font(.caption).foregroundStyle(
                .secondary)
            }
          }
          .accessibilityElement(children: .contain)
          .accessibilityIdentifier("article-block-" + block.id)
          .id(anchor(.block(article: article.id, block: block.id)))
          .onGeometryChange(
            for: CGRect.self,
            of: { proxy in
              guard let contentSpace else { return .zero }
              return proxy.frame(in: .named(contentSpace))
            },
            action: { frame in
              guard expanded, frame.height > 0 else { return }
              navigation?.reportBlockFrame?(scrollScope, article.id, block.id, frame)
            })
        }
        if article.readingStatus == .incomplete {
          Text("Some article content is unavailable.").foregroundStyle(.secondary)
        }
      } else if let summary = article.preview {
        Text(summary).font(.subheadline).lineLimit(expanded ? nil : 3)
      }
      if expanded {
        if article.body == nil {
          Text(bodyStatus)
            .font(.callout).foregroundStyle(.secondary)
        }
        if let date = article.fetchedAt { ReadingTimestamp(date: date) }
        if let url = articleURL {
          Link(destination: url) {
            Text("Read article on X").minimumTapTarget(alignment: .leading)
          }
          .accessibilityIdentifier("article-official-link")
        }
      }
    }
    .textSelection(.enabled)
    .padding(expanded ? 0 : 10)
    .frame(maxWidth: .infinity, alignment: .leading)
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("article-reading")
    .toolbar {
      if expanded, article.body != nil, let preferences, preferences.canWrite(.textSize) {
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
      if expanded, article.body != nil, let navigation {
        ToolbarItem(placement: .primaryAction) {
          if ArticleOutline(article).headings.isEmpty {
            Button("Article beginning", systemImage: "arrow.up.to.line") {
              navigation.scroll(anchor(.beginning(article: article.id)))
            }.accessibilityIdentifier("article-beginning")
          } else {
            Menu {
              Button("Article beginning") {
                navigation.scroll(anchor(.beginning(article: article.id)))
              }.accessibilityIdentifier("article-beginning")
              ForEach(ArticleOutline(article).headings) { heading in
                Button(heading.title) { navigation.scroll(anchor(heading.id)) }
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

  private func anchor(_ target: ArticleScrollTarget) -> ArticleScrollAnchor {
    ArticleScrollAnchor(scope: scrollScope, target: target)
  }

  private var bodyStatus: LocalizedStringKey {
    article.readingStatus == .unavailable
      ? "The article body could not be read." : "Article summary only."
  }

  private var articleURL: URL? {
    var parts = URLComponents()
    parts.scheme = "https"
    parts.host = "x.com"
    parts.path = "/i/article/" + article.id
    guard let url = parts.url, url.pathComponents == ["/", "i", "article", article.id] else {
      return nil
    }
    return url
  }

  /// Article paragraphs read with a tenth more line height than posts.
  private func articleSpacing(_ block: ArticleBlock) -> ArticleLineSpacing {
    ArticleLineSpacing(text: block.text.rawText, size: typography.detailSize)
  }

  @ViewBuilder private func blockText(_ block: ArticleBlock) -> some View {
    let text = Text(TextRenderer.render(block.text).attributedString())
    switch block.kind {
    case .heading:
      text.font(block.headingLevel == 1 ? .title2.bold() : .title3.bold())
    case .bullet, .numbered:
      HStack(alignment: .firstTextBaseline, spacing: 10) {
        Text(block.kind == .bullet ? "•" : String(block.ordinal ?? 1) + ".").monospacedDigit()
        text
      }.font(typography.detail).modifier(articleSpacing(block))
    case .quote:
      text.font(typography.detail).modifier(articleSpacing(block))
        .padding(.leading, 12).overlay(alignment: .leading) {
          Rectangle().fill(.secondary).frame(width: 3)
        }
    case .code:
      text.font(.body.monospaced()).padding(8).background(.quaternary)
    default:
      text.font(typography.detail).modifier(articleSpacing(block))
    }
  }
}

struct CommunityNoteReadingView: View {
  let reading: CommunityNoteReading
  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      Label("Community Notes", systemImage: "checkmark.bubble").font(.headline)

      switch reading {
      case .provided(let context):
        Text(context.title).font(.subheadline.bold())
        Text(context.text).textSelection(.enabled)
        ReadingSourcesView(sources: context.sources)
        if let explanation = context.explanation {
          Text(explanation).font(.caption).foregroundStyle(.secondary)
        }
        ReadingTimestamp(date: context.fetchedAt)
        Text("Notes can change. Refresh this post to read the latest available context.")
          .font(.caption).foregroundStyle(.secondary)
      case .unavailable:
        Text("Community Notes context could not be read.").foregroundStyle(.secondary)
      }
    }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
      .background(.quaternary, in: RoundedRectangle(cornerRadius: ReadingStyle.cardRadius))
      .accessibilityElement(children: .contain)
      .accessibilityIdentifier("community-note-reading")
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
    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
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
    ForEach(Array(sources.enumerated()), id: \.offset) { index, source in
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
    }.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
  }
}

private struct ArticleLineSpacing: ViewModifier {
  let text: String
  let size: CGFloat
  func body(content: Content) -> some View {
    content.readingLineSpacing(text, size: size, article: true)
  }
}
