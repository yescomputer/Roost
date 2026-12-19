#if canImport(UIKit)
  import RoostDomain
  import RoostIdentity
  import RoostMedia
  import SwiftUI

  /// A reply's target above the account that answers it, joined by the timeline's thread line,
  /// as X shows a reply being written: the post with its avatar, "Name ✓ @handle · 2h" and text,
  /// with the line from its avatar down to the account's (`ComposerThreadColumn`, where
  /// "Replying to @x" leads the text). It scrolls with the text, so a long target never takes
  /// the editor's room.
  struct ComposerReplyHeader: View {
    let context: ComposeContext?
    let owner: AccountRef
    let images: (any ImageLoading)?
    let environment: MediaEnvironment
    @Environment(\.readingDisplay.density) private var density

    var body: some View {
      if let post = context?.post, post.available {
        ComposerReplyTarget(post: post, owner: owner, images: images, environment: environment)
          .padding(.bottom, ReadingLayout(density).moduleSpacing)
          // From under the target's avatar to just above the account's, as the line between
          // two posts of a conversation.
          .overlay(alignment: .topLeading) {
            TimelineConversationLineSegment(dashed: false)
              .padding(.top, ReadingStyle.avatar + ReadingStyle.inlineGap)
              .padding(.bottom, ReadingStyle.inlineGap)
          }
          .frame(maxWidth: .infinity, alignment: .leading)
          .accessibilityElement(children: .contain)
          .accessibilityIdentifier("composer-target")
      }
    }
  }

  /// "Replying to @x" over a reply's text, in the post header's metadata style.
  struct ComposerReplyingTo: View {
    let context: ComposeContext?
    var body: some View {
      (context?.author.map { Text("Replying to @\($0)") } ?? Text("Replying to a post"))
        .font(ReadingStyle.metadata).foregroundStyle(.secondary)
        .accessibilityIdentifier("composer-replying-to")
    }
  }

  /// The post being answered, in the timeline's post layout without its actions.
  private struct ComposerReplyTarget: View {
    let post: QuoteRowModel
    let owner: AccountRef
    let images: (any ImageLoading)?
    let environment: MediaEnvironment
    @Environment(\.readingDisplay) private var display
    @Environment(\.readingServices.preferences) private var preferences

    var body: some View {
      let layout = ReadingLayout(display.density)
      HStack(alignment: .top, spacing: layout.columnSpacing) {
        ComposerAvatar(
          url: post.authorAvatar, owner: owner, images: images, environment: environment
        )
        .accessibilityHidden(true)
        VStack(alignment: .leading, spacing: layout.componentSpacing) {
          HStack(alignment: .firstTextBaseline, spacing: PostRowMetrics.headerNameBadgeSpacing) {
            if let name = post.author {
              PostAuthorNameLine(
                name: name,
                verified: post.authorVerified == true
                  && preferences?.showVerificationBadge != false,
                handle: preferences?.showAuthorHandle != false ? post.username : nil)
            }
            if let date = post.createdAt { PostTimeSuffix(date: date) }
          }
          if let text = post.text, !text.characters.isEmpty {
            Text(text).font(display.typography.body).lineLimit(8)
              .readingLineSpacing(text)
              .fixedSize(horizontal: false, vertical: true)
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      .accessibilityElement(children: .combine)
    }
  }

  /// A quoted post under the text as the card it becomes: the timeline's quote card itself, so
  /// the post reads the same before and after it is published. A draft opened without the post
  /// names it instead.
  struct ComposerQuotePreview: View {
    let context: ComposeContext?
    let owner: AccountRef
    let images: (any ImageLoading)?
    let environment: MediaEnvironment
    @State private var width: CGFloat?
    @Environment(\.readingDisplay.typography) private var typography

    var body: some View {
      Group {
        if let post = context?.post, let images {
          TimelineQuoteCard(
            quote: post, owner: owner, images: images, environment: environment,
            availableWidth: width ?? PostRowMetrics.fallbackContentWidth, previewOnly: true,
            history: false, openQuote: { _ in })
        } else {
          Label("Quoting a post", systemImage: "quote.bubble").labelStyle(.readingInline)
            .font(typography.metadata).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .readingCard()
        }
      }
      .onGeometryChange(for: CGFloat.self) {
        $0.size.width
      } action: {
        width = $0
      }
      .accessibilityIdentifier("composer-target")
    }
  }

  /// An avatar in the editor: the timeline's avatar where images load, its placeholder otherwise.
  struct ComposerAvatar: View {
    let url: URL?
    let owner: AccountRef
    let images: (any ImageLoading)?
    let environment: MediaEnvironment

    var body: some View {
      if let images {
        ReadingAvatar(url: url, owner: owner, images: images, environment: environment)
      } else {
        Image(systemName: "person.crop.circle.fill").resizable().foregroundStyle(.secondary)
          .frame(width: ReadingStyle.avatar, height: ReadingStyle.avatar)
          .hairline(in: Circle())
      }
    }
  }
#endif
