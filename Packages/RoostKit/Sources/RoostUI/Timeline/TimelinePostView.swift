import Foundation
import RoostAppleBridges
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostText
public import SwiftUI

struct TimelinePostView: View {
  let post: PostRowModel
  let images: any ImageLoading
  let environment: MediaEnvironment
  @State var selectedMedia: MediaIdentity?
  var expanded = false
  var previewOnly = false
  /// A preview drawn at full strength, such as the long-press preview: it still takes no
  /// input, but its controls are not dimmed as disabled.
  var vividPreview = false
  var recommendationFeedback: PostRecommendationFeedback? = nil
  let openMedia: (Media, Bool) -> Void
  var zoomScope: ReadingZoomScope? = nil
  var zoomNamespace: Namespace.ID? = nil
  var entry: EntryIdentity? = nil
  var child: String? = nil
  var conversationConnection: TimelineConversationConnection = .none
  @Environment(\.readingDisplay) var display
  @Environment(\.readingServices) var services
  @Environment(\.postActions) var actions
  // Only these two: the page rewrites the rest of the post context on its own body passes.
  @Environment(\.postContext.focalPostTranslation) var focalTranslation
  @Environment(\.postContext.managedConversationRoot) var managedConversationRoot
  @Environment(\.openRoute) var openRoute
  @Environment(\.mediaPlaybackResumeScope) var playbackResumeScope
  @Environment(\.displayScale) var scale
  @Environment(\.locale) var locale
  @Environment(\.dynamicTypeSize) var dynamicType
  @Environment(\.accessibilityReduceMotion) var reduceMotion
  @Environment(\.verticalSizeClass) var verticalSizeClass
  @Environment(\.dismiss) var dismiss
  #if DEBUG
    @Environment(\.readingDiagnostics) var diagnostics

    func recordPostStackDepth() {
      diagnostics.debugProbeSink.recordViewStackDepth("TimelinePostView.postContent")
      diagnostics.debugProbeSink.readingTypography?(
        Double(display.typography.bodySize),
        Double(display.typography.nameSize),
        Double(display.typography.metadataSize))
    }

    var shouldAutoRevealMediaWarning: Bool { diagnostics.revealsMediaWarningForDebug }
  #else
    func recordPostStackDepth() {}
    var shouldAutoRevealMediaWarning: Bool { false }
  #endif
  var preferences: PreferencesModel? { services.preferences }
  var translationSettings: TranslationSettingsModel? { services.translationSettings }
  #if canImport(UIKit)
    var browser: BrowserOpener? { actions.browserOpener }
  #endif
  var imageQuality: ImageQualityPreference { display.imageQuality }
  var typography: ReadingTypography { display.typography }
  var mediaSize: MediaSize { display.mediaSize }
  var pageBackground: Color? { display.pageBackground }
  var density: ReadingDensity { display.density }
  var interactions: PostInteractionsModel? { actions.interactions }
  var editHistoryAvailable: Bool { actions.editHistoryAvailable }
  var postInteractionDirectories: Set<PostInteractionDirectory> { actions.interactionDirectories }
  var mediaSaver: MediaSaver? { services.mediaSaver }
  var mediaSaveFeedback: MediaSaveFeedback? { actions.mediaSaveFeedback }
  var mediaOperations: MediaOperations? { services.mediaOperations }
  var nativeActions: PostActionsModel? { actions.native }
  var sensitiveSettings: SensitiveMediaSettingsModel? { services.sensitiveMediaSettings }
  var compose: ComposeOpener? { actions.compose }
  var interactionsPollVoting: PollVotingModel? { actions.pollVoting }
  var deletePost: DeletePostAction? { actions.deletePost }
  var deletion: PostDeletionModel? { actions.deletion }
  var exportPostImage: PostImageExportAction? { actions.exportPostImage }
  var postManagementPresentation: PostManagementPresentation? { actions.managementPresentation }
  var hiddenReplyPresentation: HiddenReplyPresentation? { actions.hiddenReplyPresentation }
  var postReportPresentation: PostReportPresentation? { actions.reportPresentation }
  var mediaLayout: MediaLayoutModel? { services.mediaLayout }
  var postDetailPreheat: PostDetailPreheatCoordinator? { services.postDetailPreheat }
  @State var quickSave: MediaSavePresentation?
  @State var showsAnalytics = false
  @State var showingFullText = false
  @State var textHeight: CGFloat = 0
  @State var fullTextHeight: CGFloat = 0
  @State var width: CGFloat = 320
  @State private var localTranslation = PostTranslationModel()
  var sharedTranslation: PostTranslationModel? {
    guard expanded, let focalTranslation,
      focalTranslation.owner == post.owner, focalTranslation.post == post.id
    else { return nil }
    return focalTranslation.model
  }
  var translation: PostTranslationModel { sharedTranslation ?? localTranslation }
  /// The revealed state is local to this browsing view; it is not persisted or shared.
  @State var revealedMediaWarning = false
  @State var confirmingDelete = false
  var body: some View {
    let translationSnapshot = resolveTranslationSnapshot()
    lifecycle(
      PostStage {
        VStack(alignment: .leading, spacing: ReadingLayout(density).componentSpacing) {
          if let name = post.repostedBy {
            Button {
              if let user = post.repostedByUser { openRoute?.open(.user(.id(user))) }
            } label: {
              // Full width and taller than the caption, so a near miss does not open the post;
              // 32 pt keeps the timeline's density.
              Label("\(name) reposted", systemImage: "arrow.2.squarepath")
                .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
                .contentShape(Rectangle())
            }.buttonStyle(.plain).font(typography.metadata.weight(.medium))
              .foregroundStyle(.secondary)
              .padding(
                .leading,
                dynamicType.isAccessibilitySize
                  ? 0 : ReadingStyle.avatar + ReadingLayout(density).columnSpacing
              )
              .disabled(post.repostedByUser == nil).accessibilityIdentifier("post-reposted-by")
          }
          HStack(alignment: .top, spacing: ReadingLayout(density).columnSpacing) {
            // A focused post spans the column: its avatar moves into the header row.
            if post.available, let author = post.author, !dynamicType.isAccessibilitySize,
              !expanded
            {
              avatarColumn(author)
            }
            PostStage { postContent(translationSnapshot) }
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      },
      translationSnapshot: translationSnapshot)
  }

  func postContent(_ translationSnapshot: PostTranslationSnapshot) -> some View {
    VStack(alignment: .leading, spacing: ReadingLayout(density).componentSpacing) {
      let _ = recordPostStackDepth()
      if deletion?.isPending(post) == true {
        HStack(spacing: ReadingStyle.columnSpacing) {
          ProgressView()
          Text("Deleting…")
        }.font(.callout)
          .accessibilityIdentifier("post-deleting")
      }
      if post.available {
        if expanded, !dynamicType.isAccessibilitySize, post.author != nil,
          conversationConnection.connectsAbove || conversationConnection.hasGapAbove
        {
          TimelineConversationLineSegment(dashed: conversationConnection.hasGapAbove)
            .frame(width: ReadingStyle.avatar, height: 10)
        }
        if post.author != nil || hasPostMenu {
          PostStage { postHeaderRow(translationSnapshot) }
        }
        if let handle = post.replyHandle, post.replyTo != nil {
          Text("Replying to @\(handle)").font(typography.metadata).foregroundStyle(.secondary)
        }
        if translationSnapshot.hasTranslationControls {
          PostStage { translationRow(translationSnapshot) }
        }
        if let shown = translationSnapshot.shownBody {
          // The link at the end of the text hangs a little below it, where the action bar's
          // targets begin: there the link wins, so a tap meant for it is never a write.
          PostStage { postBodyText(shown) }.zIndex(1)
        }
        if let bilingual = translationSnapshot.bilingualTranslatedBody {
          PostStage { bilingualTranslationBlock(bilingual) }.zIndex(1)
        }
        if let disclosure = post.disclosure { PostDisclosureLabels(disclosure: disclosure) }
        if hasReadingActions(translationSnapshot) {
          PostStage { readingActions(translationSnapshot) }
        }
        if let card = post.card {
          PostStage {
            PostCardView(
              card: card, owner: post.owner, images: images, environment: environment,
              availableWidth: width, expanded: expanded, postID: post.id, author: post.author?.id,
              compact: post.quote != nil && !expanded)
          }
        }
        if let article = post.article {
          PostStage {
            ArticleReadingView(
              article: article, expanded: expanded,
              scrollScope: ArticleScrollScope(
                owner: post.owner, post: post.id, entry: entry, child: child)
            ) { media in
              if post.mediaAccess(
                settings: sensitiveSettings?.settings(for: post.owner),
                revealed: revealedMediaWarning
              ).isAllowed {
                articleMedia(media)
              }
            }
          }
        }
        if expanded, let note = post.communityNote {
          CommunityNoteReadingView(reading: note)
        }
        if !post.media.isEmpty {
          PostStage { postMediaSection }
        }
        if let quote = post.quote {
          PostStage { postQuoteSection(quote) }
        }
        // This strip has its own exact hit region, separated from the reading surface.
        if post.readOnlyHistory {
          if let date = post.createdAt {
            ReadingDate(date: date, exact: true, includesTime: true)
              .font(.footnote).foregroundStyle(.secondary)
              .accessibilityIdentifier("post-version-time")
          }
        } else if expanded {
          PostStage { detailFooter }
        } else {
          // The bar's 44 pt targets take up the row's spacing above and below them instead of
          // adding to it; they still stop at the text's last line and at the row's edge.
          let layout = ReadingLayout(density)
          PostActionBar(
            post: post, mode: previewOnly ? .preview : .interactive, dimsPreview: !vividPreview
          )
          .padding(.top, -layout.componentSpacing)
          .padding(.bottom, -min(layout.rowBottom, 6))
        }
      } else {
        Label(
          post.deletedByYou ? "You deleted this post" : "This post is unavailable",
          systemImage: "text.badge.xmark"
        ).foregroundStyle(
          .secondary
        ).padding(.vertical, 10).accessibilityIdentifier(expanded ? "post-detail" : "timeline-post")
        if expanded, post.deletedByYou {
          Button {
            dismiss()
          } label: {
            Text("Back").minimumTapTarget()
          }
          .accessibilityIdentifier("deleted-post-back")
        }
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { measured in
      let next = max(1, measured)
      guard abs(width - next) > 0.5 else { return }
      let needsWidth =
        !post.readingMedia.isEmpty || post.quote != nil || post.card != nil
        || post.article != nil
        || (bodyLayout.canCollapse && !showingFullText
          && translationSnapshot.shownBody.map {
            TextLineBound.mayExceed(
              $0.text, lines: bodyLayout.lines, width: min(width, next),
              size: expanded ? typography.detailSize : typography.bodySize)
          } == true)
      if needsWidth { width = next }
    }
  }

  @ViewBuilder func postHeaderRow(_ translationSnapshot: PostTranslationSnapshot) -> some View {
    if let author = post.author, expanded, !dynamicType.isAccessibilitySize {
      HStack(alignment: .center, spacing: ReadingLayout(density).columnSpacing) {
        authorAvatar(author)
        if previewOnly {
          authorLabel(author)
        } else {
          NavigationLink(value: AppRoute.user(.id(author.id))) {
            authorLabel(author)
          }.buttonStyle(.plain).pointerHighlight().accessibilityIdentifier("post-author")
        }
        Spacer(minLength: 0)
      }
      // As in a timeline row, the menu's 44 pt target hangs over the row instead of setting
      // its height; the row keeps room for the visible glyph.
      .padding(.trailing, showsHeaderMenu ? Self.headerMenuGlyph + 6 : 0)
      .overlay(alignment: .trailing) {
        if showsHeaderMenu { headerPostMenu(translationSnapshot) }
      }
    } else if let author = post.author {
      // Accessibility sizes stack the author row, so names wrap by words, not syllables.
      let rowLayout =
        dynamicType.isAccessibilitySize
        ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
        : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 8))
      rowLayout {
        if dynamicType.isAccessibilitySize {
          HStack {
            authorAvatar(author)
            Spacer()
          }
          // The menu's target hangs over the avatar's line instead of setting its height.
          .overlay(alignment: .trailing) {
            if hasPostMenu { headerPostMenu(translationSnapshot) }
          }
        }
        if previewOnly {
          authorLabel(author)
        } else {
          NavigationLink(value: AppRoute.user(.id(author.id))) {
            authorLabel(author)
          }.buttonStyle(.plain).pointerHighlight().accessibilityIdentifier("post-author")
        }
        if !dynamicType.isAccessibilitySize { Spacer(minLength: 4) }
        if let date = post.createdAt, !expanded, !post.readOnlyHistory {
          ReadingDate(date: date).font(typography.metadata).foregroundStyle(.secondary)
            .lineLimit(dynamicType.isAccessibilitySize ? nil : 1)
            .fixedSize(horizontal: !dynamicType.isAccessibilitySize, vertical: true)
        }
      }
      // The menu's 44 pt target hangs from the row's top edge instead of setting its height,
      // so the name lines up with the avatar; the row keeps room for the visible glyph.
      .padding(.trailing, showsHeaderMenu ? Self.headerMenuGlyph + 6 : 0)
      .overlay(alignment: .topTrailing) {
        if showsHeaderMenu { headerPostMenu(translationSnapshot) }
      }
    } else if hasPostMenu {
      HStack {
        Spacer()
        headerPostMenu(translationSnapshot)
      }
    }
  }

  @ViewBuilder func postBodyText(_ shown: ReadingBody) -> some View {
    let text = shown.text
    let isRTL = shown.script.rightToLeft
    let size = expanded ? typography.detailSize : typography.bodySize
    // A text too short to reach the line limit needs no hidden full-height copy to say so.
    let measuresFullText =
      bodyLayout.canCollapse && !showingFullText
      && TextLineBound.mayExceed(text, lines: bodyLayout.lines, width: width, size: size)
    // The link that shows the rest ends the last visible line, so a long post takes no row of
    // its own for it and the row does not grow once the text has been measured.
    let cutShort = measuresFullText && fullTextHeight > textHeight + 1
    let tail =
      cutShort
      ? PostBodyTail.Metrics(
        link: ReadingActionButton.titleWidth(expansionTitle, size: size),
        ellipsis: ReadingActionButton.titleWidth(PostBodyTail.mark, size: size),
        gap: (size / 4).rounded())
      : nil
    // The visible text and the hidden full-height copy share one font and line spacing, so
    // the Show more threshold matches what is drawn.
    postBodyTail(
      Text(text).font(.system(size: size))
        .readingLineSpacing(cjk: shown.script.cjk, size: size)
        .multilineTextAlignment(isRTL ? .trailing : .leading)
        .frame(maxWidth: .infinity, alignment: isRTL ? .trailing : .leading)
        .environment(\.layoutDirection, isRTL ? .rightToLeft : .leftToRight)
        .modifier(PostBodySelection(enabled: expanded || post.readOnlyHistory))
        .accessibilityIdentifier(expanded ? "post-detail" : "timeline-post")
        .lineLimit(bodyLayout.lineLimit(revealed: showingFullText)),
      tail: tail, size: size, rightToLeft: isRTL
    )
    .onGeometryChange(
      for: CGFloat.self, of: { measuresFullText ? $0.size.height : 0 }
    ) { measured in
      if abs(textHeight - measured) > 0.5 { textHeight = measured }
    }
    .background(alignment: .topLeading) {
      if measuresFullText {
        Text(text).font(.system(size: size)).readingLineSpacing(cjk: shown.script.cjk, size: size)
          .multilineTextAlignment(isRTL ? .trailing : .leading)
          .fixedSize(horizontal: false, vertical: true)
          .hidden().accessibilityHidden(true)
          .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { measured in
            if abs(fullTextHeight - measured) > 0.5 { fullTextHeight = measured }
          }
      }
    }
    if bodyLayout.canCollapse, showingFullText {
      // Under the whole text the link has a row; its target takes up the spacing above it, and
      // the action bar takes up the spacing below.
      ReadingActionButton(title: expansionTitle, identifier: "post-expand") { toggleFullText() }
        .buttonStyle(.plain)
        .padding(.top, -ReadingLayout(density).componentSpacing)
    }
  }

  /// A post that can collapse draws its own last line and lays the link over its end; the
  /// link's 44 pt target hangs from that line without taking room in the row. Other posts,
  /// which may be selected, keep the system's drawing.
  @ViewBuilder func postBodyTail(
    _ content: some View, tail: PostBodyTail.Metrics?, size: CGFloat, rightToLeft: Bool
  ) -> some View {
    if bodyLayout.canCollapse {
      content
        .textRenderer(
          PostBodyTailRenderer(metrics: tail, width: width, size: size, rightToLeft: rightToLeft)
        )
        .overlayPreferenceValue(Text.LayoutKey.self) { layouts in
          if let tail, let text = layouts.first, let last = text.layout.last,
            let placed = PostBodyTail.resolve(
              layout: text.layout, width: width, metrics: tail, rightToLeft: rightToLeft)
          {
            GeometryReader { proxy in
              let origin = proxy[text.origin]
              ReadingActionButton(
                title: expansionTitle, identifier: "post-expand", titleSize: size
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
  func toggleFullText() {
    withAnimation(reduceMotion ? nil : .snappy(duration: 0.25)) { showingFullText.toggle() }
  }

  @ViewBuilder var postMediaSection: some View {
    let access = post.mediaAccess(
      settings: sensitiveSettings?.settings(for: post.owner), revealed: revealedMediaWarning)
    if access.isMasked, let warning = access.warning {
      PostMediaWarningMask(warning: warning) { revealedMediaWarning = true }
    } else if access.isAllowed {
      mediaGrid
    }
  }

  @ViewBuilder func postQuoteSection(_ quote: QuoteRowModel) -> some View {
    let card = TimelineQuoteCard(
      quote: quote, owner: post.owner, images: images, environment: environment,
      availableWidth: width, previewOnly: previewOnly, history: post.readOnlyHistory,
      openQuote: { openQuote($0) })
    if let id = quote.id {
      card.modifier(
        ReadingZoomSourceModifier(
          source: zoomSource(.quote(id)), owner: post.owner))
    } else {
      card
    }
  }

  var bodyLayout: PostBodyLayout {
    PostBodyLayout(
      collapse: preferences?.collapseLongPosts ?? true,
      lines: preferences?.postLineLimit ?? PostLineLimit.defaultValue,
      expanded: expanded, history: post.readOnlyHistory,
      accessibility: dynamicType.isAccessibilitySize)
  }

  func lifecycle<Content: View>(
    _ content: Content, translationSnapshot: PostTranslationSnapshot
  ) -> some View {
    presentationLifecycle(
      PostStage { interactionLifecycle(content) }, translationSnapshot: translationSnapshot)
  }

  func interactionLifecycle<Content: View>(_ content: Content) -> some View {
    content
      .onAppear {
        if shouldAutoRevealMediaWarning { revealedMediaWarning = true }
      }
      .disabled((previewOnly && !vividPreview) || deletion?.isPending(post) == true)
      .allowsHitTesting(!previewOnly && deletion?.isPending(post) != true)
      .overlay {
        if deletion?.isPending(post) == true {
          ProgressView("Deleting…").padding().background(
            .regularMaterial, in: RoundedRectangle(cornerRadius: ReadingStyle.cardRadius)
          )
          .accessibilityIdentifier("post-deleting")
        }
      }
      .contentShape(Rectangle())
      // A row contains independent links, media and voting controls. A background tap opens
      // the post; native child controls keep their own actions rather than nesting buttons.
      .gesture(
        TapGesture().onEnded { openPost() },
        including: previewOnly ? .none : expanded ? .subviews : .all
      )
      .environment(\.postActions, post.readOnlyHistory ? actions.readOnlyHistory : actions)
      .onChange(of: preferences?.collapseLongPosts) { showingFullText = false }
      .onChange(of: preferences?.postLineLimit) { showingFullText = false }
  }

  func presentationLifecycle<Content: View>(
    _ content: Content, translationSnapshot: PostTranslationSnapshot
  ) -> some View {
    content
      // The preview is the whole post as it reads, media and quote included, on the page's
      // own color, rather than a partial text-only copy or a see-through lifted row.
      .contextMenu {
        if !post.readOnlyHistory, !previewOnly { postMenu(translationSnapshot) }
      } preview: {
        TimelinePostView(
          post: post, images: images, environment: environment, previewOnly: true,
          vividPreview: true, openMedia: { _, _ in }
        )
        .padding(16)
        .frame(width: min(440, width + ReadingStyle.avatar + 48), alignment: .leading)
        .background(pageBackground.map(AnyShapeStyle.init) ?? AnyShapeStyle(.background))
      }
      .alert("Delete this post?", isPresented: $confirmingDelete) {
        if let deletePost, post.id != nil {
          Button("Delete", role: .destructive) {
            // A refused deletion is reported by the shell as a banner with Retry.
            Task { _ = await deletePost.perform(post) }
          }
        }
        Button("Cancel", role: .cancel) {}
      } message: {
        Text("It is removed from X. This can't be undone.")
      }
      .sheet(isPresented: $showsAnalytics) {
        if let id = post.id, let source = nativeActions?.analytics {
          PostAnalyticsView(
            post: id, createdAt: post.createdAt, owner: post.owner, source: source)
        }
      }
      .sheet(item: $quickSave) { presentation in
        if let mediaSaver {
          MediaSaveResultsView(
            presentation: presentation, saver: mediaSaver,
            images: images, environment: environment)
        }
      }
      .modifier(
        PostLinkDragModifier(
          link: previewOnly || deletion?.isPending(post) == true ? nil : post.draggingLink)
      )
      .modifier(
        PostTranslationLifecycle(
          translation: translation, input: translationSnapshot.input, previewOnly: previewOnly,
          pageOwned: sharedTranslation != nil))

  }
  @ViewBuilder func avatarColumn(_ author: UserRowModel) -> some View {
    if conversationConnection.isConnected {
      VStack(spacing: 3) {
        if conversationConnection.connectsAbove || conversationConnection.hasGapAbove {
          TimelineConversationLineSegment(dashed: conversationConnection.hasGapAbove)
            .frame(height: 10)
        }
        authorAvatar(author)
        if conversationConnection.connectsBelow || conversationConnection.hasGapBelow {
          TimelineConversationLineSegment(dashed: conversationConnection.hasGapBelow)
            .frame(minHeight: 16, maxHeight: .infinity)
        }
      }
      .frame(width: ReadingStyle.avatar)
    } else {
      authorAvatar(author)
    }
  }
  @ViewBuilder func authorAvatar(_ author: UserRowModel) -> some View {
    let avatar = ReadingAvatar(
      url: author.avatar, owner: post.owner, images: images, environment: environment)
    if previewOnly {
      avatar
    } else {
      NavigationLink(value: AppRoute.user(.id(author.id))) { avatar }
        .buttonStyle(.plain).pointerHighlight().accessibilityLabel(Text(author.name))
    }
  }
  func authorLabel(_ author: UserRowModel) -> some View {
    VStack(alignment: .leading, spacing: 2) {
      HStack(spacing: 4) {
        Text(author.name).font(typography.name)
          .lineLimit(dynamicType.isAccessibilitySize ? nil : 1)
        if author.verified == true, preferences?.showVerificationBadge != false {
          Image(systemName: "checkmark.seal.fill")
            .font(.caption)
            .foregroundStyle(.tint)
            .accessibilityHidden(true)
            .accessibilityIdentifier("author-verified-badge")
        }
      }
      if let username = author.username, preferences?.showAuthorHandle != false {
        Text("@\(username)").font(typography.metadata).foregroundStyle(.secondary)
          .lineLimit(dynamicType.isAccessibilitySize ? nil : 1)
      }
    }
  }
  var expansionTitle: String {
    showingFullText ? String(localized: "Show less") : String(localized: "Show more")
  }
  var composeContext: ComposeContext {
    ComposeContext(author: post.author?.username, text: post.text.map { String($0.characters) })
  }
  func openPost() {
    guard !previewOnly, !post.readOnlyHistory, let id = post.id else { return }
    let mediaAllowed = post.mediaAccess(
      settings: sensitiveSettings?.settings(for: post.owner), revealed: revealedMediaWarning
    ).isAllowed
    postDetailPreheat?.preheat(
      post, images: images, environment: environment, preference: imageQuality,
      mediaAllowed: mediaAllowed, availableWidth: width, scale: scale)
    openRoute?.open(.post(id))
  }
  func openQuote(_ id: PostIdentity) {
    openRoute?.open(.post(id), zoomSource: zoomSource(.quote(id)))
  }
  nonisolated enum QuoteBody: Equatable { case unavailable, text, none }
  /// Only a quote X could not show is unavailable; an available one may have no text at all.
  nonisolated static func quoteBody(available: Bool, text: AttributedString?) -> QuoteBody {
    guard available else { return .unavailable }
    return text?.characters.isEmpty == false ? .text : .none
  }
  static let quoteAvatar: CGFloat = 20
  static let quoteThumbnail: CGFloat = 72
  static let quoteMediaHeight: CGFloat = 160
  @ViewBuilder func postMenu(_ translationSnapshot: PostTranslationSnapshot) -> some View {
    // Sharing and copying the link are frequent, so they open the menu instead of a submenu.
    // Groups are split by dividers: a menu section would drop its items' identifiers.
    if post.canonicalLink != nil || (exportPostImage != nil && post.available && post.id != nil) {
      // The frequent first group sits as one row of icons at the top of the menu.
      ControlGroup {
        if let url = post.canonicalLink {
          ShareLink(item: url) { Label("Share via…", systemImage: "square.and.arrow.up") }
          Button("Copy link", systemImage: "link") { ReadingClipboard.copy(url.absoluteString) }
        }
        if let exportPostImage, post.available, post.id != nil {
          Button("Share as Image", systemImage: "photo.on.rectangle.angled") {
            exportPostImage(post, translation: translationSnapshot.exportTranslation)
          }
          .accessibilityIdentifier("post-share-image")
        }
      }
      .controlGroupStyle(.compactMenu)
      Divider()
    }
    if let id = post.id { PostWindowButton(post: id, owner: post.owner) }
    if let compose, let id = post.id, post.available {
      Divider()
      Button("Reply", systemImage: "bubble.left") { compose.open(.reply(id), composeContext) }
      Button("Quote", systemImage: "quote.bubble") {
        compose.open(.quote(id), composeContext)
      }.accessibilityIdentifier("quote")
      Divider()
    }
    linkMenu(translationSnapshot)
    if let recommendationFeedback { TimelineFeedbackActions(feedback: recommendationFeedback) }
    // Deleting stays last and on its own, like removal in the other menus.
    if isOwnPost, deletePost != nil, post.id != nil {
      Divider()
      Button("Delete post", systemImage: "trash", role: .destructive) {
        confirmingDelete = true
      }.accessibilityIdentifier("delete-post")
    }
  }
}
