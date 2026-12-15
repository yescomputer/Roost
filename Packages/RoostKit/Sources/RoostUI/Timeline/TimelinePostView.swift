import Foundation
import RoostAppleBridges
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostText
public import SwiftUI

/// Selects which portion of a post `TimelinePostView` renders.
/// Ordinary posts and non-expanded Article previews use `.full`; an expanded detail Article splits
/// into `.articleHeader`, individual paragraph items, and `.articleTail` sharing the same post state.
nonisolated enum TimelinePostSection: Hashable, Sendable {
  case full
  case articleHeader
  case articleTail
}

struct TimelinePostView: View {
  let post: PostRowModel
  let images: any ImageLoading
  let environment: MediaEnvironment
  var expanded = false
  var section: TimelinePostSection = .full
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
  var rowStateItem: TimelineRowStateKey.Item? = nil
  var conversationConnection: TimelineConversationConnection = .none
  @Environment(\.readingDisplay) var display
  @Environment(\.readingServices) var services
  @Environment(\.postActions) var actions
  // Narrow keypaths: the page rewrites other fields of `postContext` on its own body passes.
  @Environment(\.postContext.focalPostTranslation) var focalTranslation
  @Environment(\.postContext.timelineContainerWidth) var containerWidth
  @Environment(\.postContext.rowState) var rowState
  @Environment(\.openRoute) var openRoute
  @Environment(\.mediaPlaybackResumeScope) var playbackResumeScope
  @Environment(\.displayScale) var scale
  @Environment(\.locale) var locale
  @Environment(\.dynamicTypeSize) var dynamicType
  @Environment(\.accessibilityReduceMotion) var reduceMotion
  @Environment(\.verticalSizeClass) var verticalSizeClass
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
  var imageQuality: ImageQualityPreference { display.imageQuality }
  var typography: ReadingTypography { display.typography }
  var mediaSize: MediaSize { display.mediaSize }
  var pageBackground: Color? { display.pageBackground }
  var density: ReadingDensity { display.density }
  var interactions: PostInteractionsModel? { actions.interactions }
  var editHistoryAvailable: Bool { actions.editHistoryAvailable }
  var postInteractionDirectories: Set<PostInteractionDirectory> { actions.interactionDirectories }
  var mediaSaver: MediaSaver? { services.mediaSaver }
  var nativeActions: PostActionsModel? { actions.native }
  var sensitiveSettings: SensitiveMediaSettingsModel? { services.sensitiveMediaSettings }
  var interactionsPollVoting: PollVotingModel? { actions.pollVoting }
  var deletePost: DeletePostAction? { actions.deletePost }
  var deletion: PostDeletionModel? { actions.deletion }
  var mediaLayout: MediaLayoutModel? { services.mediaLayout }
  var postDetailPreheat: PostDetailPreheatCoordinator? { services.postDetailPreheat }
  @State private var menuStateBox = LazyStateBox<TimelinePostMenuState>()
  var menuState: TimelinePostMenuState { menuStateBox.value }
  @State private var localShowingFullText = false
  @State var textHeight: CGFloat = 0
  @State var fullTextHeight: CGFloat = 0
  @State var measuredWidth: CGFloat? = nil
  var activeRowState: TimelineRowStateStore? { previewOnly ? nil : rowState }
  var resolvedRowStateItem: TimelineRowStateKey.Item? {
    if let rowStateItem { return rowStateItem }
    if let entry, let child { return .entry(entry, child: child) }
    return nil
  }
  var postStateKey: TimelineRowStateKey? {
    resolvedRowStateItem.map { TimelineRowStateKey(item: $0, placement: .post(post.id)) }
  }
  var showingFullText: Bool {
    if let activeRowState, let postStateKey {
      return activeRowState.isTextExpanded(for: postStateKey)
    }
    return localShowingFullText
  }
  func setShowingFullText(_ expanded: Bool) {
    if let activeRowState, let postStateKey {
      activeRowState.setTextExpanded(expanded, for: postStateKey)
    } else {
      localShowingFullText = expanded
    }
  }
  var estimatedWidth: CGFloat {
    Self.estimatedContentWidth(
      containerWidth: containerWidth,
      hasAvatarColumn: post.available && post.author != nil && !dynamicType.isAccessibilitySize
        && !expanded,
      density: density,
      previewOnly: previewOnly)
  }
  var usesMeasuredFallbackWidth: Bool { previewOnly || containerWidth == nil }
  var width: CGFloat {
    usesMeasuredFallbackWidth ? (measuredWidth ?? estimatedWidth) : estimatedWidth
  }
  @State private var localTranslationBox = LazyStateBox<PostTranslationModel>()
  var sharedTranslation: PostTranslationModel? {
    guard expanded, let focalTranslation,
      focalTranslation.owner == post.owner, focalTranslation.post == post.id
    else { return nil }
    return focalTranslation.model
  }
  var translation: PostTranslationModel {
    if let sharedTranslation { return sharedTranslation }
    if let activeRowState, let postStateKey {
      return activeRowState.translation(for: postStateKey)
    }
    return localTranslationBox.value
  }
  /// The revealed state is local to this browsing page and occurrence; it is not persisted or
  /// shared across pages.
  @State private var localRevealedMediaWarning = false
  var revealedMediaWarning: Bool {
    if let activeRowState, let postStateKey {
      return activeRowState.isMediaWarningRevealed(for: postStateKey)
    }
    return localRevealedMediaWarning
  }
  func revealMediaWarning() {
    if let activeRowState, let postStateKey {
      activeRowState.setMediaWarningRevealed(true, for: postStateKey)
    } else {
      localRevealedMediaWarning = true
    }
  }
  var body: some View {
    let translationSnapshot = resolveTranslationSnapshot()
    let isDeleting = deletion?.isPending(post) == true
    lifecycle(
      PostStage {
        if section == .articleTail {
          PostStage { postTailContent(translationSnapshot) }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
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
              PostStage { postContent(translationSnapshot, isDeleting: isDeleting) }
            }
          }
          .frame(maxWidth: .infinity, alignment: .leading)
        }
      },
      translationSnapshot: translationSnapshot, isDeleting: isDeleting)
  }

  func postContent(_ translationSnapshot: PostTranslationSnapshot, isDeleting: Bool) -> some View {
    VStack(alignment: .leading, spacing: ReadingLayout(density).componentSpacing) {
      let _ = recordPostStackDepth()
      if isDeleting {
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
        if section == .articleHeader {
          if let article = post.article, let body = article.body {
            PostStage {
              ArticleHeaderView(article: article, cover: body.cover) { media in
                if post.mediaAccess(
                  settings: sensitiveSettings?.settings(for: post.owner),
                  revealed: revealedMediaWarning
                ).isAllowed {
                  articleMedia(media)
                }
              }
            }
          }
        } else {
          if let article = post.article {
            PostStage {
              ArticleReadingView(article: article, expanded: expanded)
            }
          }
          postTrailingSections
        }
      } else {
        Label(
          post.deletedByYou ? "You deleted this post" : "This post is unavailable",
          systemImage: "text.badge.xmark"
        ).foregroundStyle(
          .secondary
        ).padding(.vertical, 10).accessibilityIdentifier(expanded ? "post-detail" : "timeline-post")
        if expanded, post.deletedByYou {
          DeletedPostBackButton()
        }
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .modifier(
      PostPreviewWidthMeasurement(
        enabled: usesMeasuredFallbackWidth,
        width: width,
        estimatedWidth: estimatedWidth,
        needsWidth: { next in
          !post.readingMedia.isEmpty || post.quote != nil || post.card != nil
            || post.article != nil
            || (bodyLayout.canCollapse && !showingFullText
              && translationSnapshot.shownBody.map {
                TextLineBound.mayExceed(
                  $0.text, lines: bodyLayout.lines, width: min(width, next),
                  size: expanded ? typography.detailSize : typography.bodySize)
              } == true)
        },
        measuredWidth: $measuredWidth)
    )
  }

  /// Renders everything following the expanded Article's paragraph blocks: article footer,
  /// community note, post media, quote card, and detail timestamp/action/count footer.
  func postTailContent(_ translationSnapshot: PostTranslationSnapshot) -> some View {
    VStack(alignment: .leading, spacing: ReadingLayout(density).componentSpacing) {
      if let article = post.article {
        ArticleFooterView(article: article)
      }
      postTrailingSections
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  @ViewBuilder private var postTrailingSections: some View {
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
  }

  @ViewBuilder func postHeaderRow(_ translationSnapshot: PostTranslationSnapshot) -> some View {
    if let author = post.author, expanded, !dynamicType.isAccessibilitySize {
      HStack(alignment: .center, spacing: ReadingLayout(density).columnSpacing) {
        authorAvatar(author)
        if previewOnly {
          authorLabel(author)
        } else {
          authorRouteLink(author) {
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
          authorRouteLink(author) {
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
        .transition(.identity)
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
                title: String(localized: "Show more"), identifier: "post-expand", titleSize: size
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
  func toggleFullText() {
    let next = !showingFullText
    withAnimation(reduceMotion ? nil : .snappy(duration: 0.25)) { setShowingFullText(next) }
  }

  @ViewBuilder var postMediaSection: some View {
    let access = post.mediaAccess(
      settings: sensitiveSettings?.settings(for: post.owner), revealed: revealedMediaWarning)
    if access.isMasked, let warning = access.warning {
      PostMediaWarningMask(warning: warning) { revealMediaWarning() }
    } else if access.isAllowed {
      mediaGrid
    }
  }

  @ViewBuilder func postQuoteSection(_ quote: QuoteRowModel) -> some View {
    let card = TimelineQuoteCard(
      quote: quote, owner: post.owner, images: images, environment: environment,
      availableWidth: width, previewOnly: previewOnly, history: post.readOnlyHistory,
      rowStateItem: resolvedRowStateItem,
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
    _ content: Content, translationSnapshot: PostTranslationSnapshot, isDeleting: Bool
  ) -> some View {
    presentationLifecycle(
      PostStage { interactionLifecycle(content, isDeleting: isDeleting) },
      translationSnapshot: translationSnapshot, isDeleting: isDeleting)
  }

  func interactionLifecycle<Content: View>(_ content: Content, isDeleting: Bool) -> some View {
    content
      .onAppear {
        if shouldAutoRevealMediaWarning { revealMediaWarning() }
      }
      .disabled((previewOnly && !vividPreview) || isDeleting)
      .allowsHitTesting(!previewOnly && !isDeleting)
      .overlay {
        if isDeleting, section != .articleTail {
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
      .onChange(of: preferences?.collapseLongPosts) { setShowingFullText(false) }
      .onChange(of: preferences?.postLineLimit) { setShowingFullText(false) }
  }

  func presentationLifecycle<Content: View>(
    _ content: Content, translationSnapshot: PostTranslationSnapshot, isDeleting: Bool
  ) -> some View {
    @Bindable var menuState = menuState
    return
      content
      // The preview is the whole post as it reads, media and quote included, on the page's
      // own color, rather than a partial text-only copy or a see-through lifted row.
      .contextMenu {
        if !post.readOnlyHistory, !previewOnly { postMenuContent(translationSnapshot) }
      } preview: {
        TimelinePostView(
          post: post, images: images, environment: environment, previewOnly: true,
          vividPreview: true, openMedia: { _, _ in }
        )
        .padding(16)
        .frame(width: min(440, width + ReadingStyle.avatar + 48), alignment: .leading)
        .background(pageBackground.map(AnyShapeStyle.init) ?? AnyShapeStyle(.background))
      }
      .alert("Delete this post?", isPresented: $menuState.confirmingDelete) {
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
      .sheet(isPresented: $menuState.showsAnalytics) {
        if let id = post.id, let source = nativeActions?.analytics {
          PostAnalyticsView(
            post: id, createdAt: post.createdAt, owner: post.owner, source: source)
        }
      }
      .sheet(item: $menuState.quickSave) { presentation in
        if let mediaSaver {
          MediaSaveResultsView(
            presentation: presentation, saver: mediaSaver,
            images: images, environment: environment)
        }
      }
      .modifier(
        PostLinkDragModifier(
          link: previewOnly || isDeleting ? nil : post.draggingLink)
      )
      .modifier(
        PostTranslationLifecycle(
          translation: translation, input: translationSnapshot.input, previewOnly: previewOnly,
          pageOwned: sharedTranslation != nil, enabled: section != .articleTail))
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
      authorRouteLink(author) { avatar }
        .buttonStyle(.plain).pointerHighlight().accessibilityLabel(Text(author.name))
    }
  }
  @ViewBuilder func authorRouteLink<Label: View>(
    _ author: UserRowModel, @ViewBuilder label: () -> Label
  ) -> some View {
    if let openRoute {
      Button(action: { openRoute.open(.user(.id(author.id))) }, label: label)
    } else {
      NavigationLink(value: AppRoute.user(.id(author.id)), label: label)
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
  static let fallbackWidth: CGFloat = 320
  static let quoteAvatar: CGFloat = 20
  static let quoteThumbnail: CGFloat = 72
  static let quoteMediaHeight: CGFloat = 160
  /// Computes the content column width from the collection container width, matching
  /// `TimelineRowView` padding, reading-width cap, and the optional avatar gutter.
  /// Falls back to `fallbackWidth` in previews or standalone views without a container width.
  static func estimatedContentWidth(
    containerWidth: CGFloat?, hasAvatarColumn: Bool, density: ReadingDensity,
    previewOnly: Bool = false
  ) -> CGFloat {
    guard !previewOnly, let containerWidth, containerWidth.isFinite, containerWidth > 0 else {
      return fallbackWidth
    }
    let rowWidth = min(containerWidth, ReadingStyle.readingWidth) - 2 * ReadingStyle.pageInset
    let gutter = hasAvatarColumn ? ReadingStyle.avatar + ReadingLayout(density).columnSpacing : 0
    return max(1, rowWidth - gutter)
  }
  func postMenuContent(_ translationSnapshot: PostTranslationSnapshot) -> TimelinePostMenuContent {
    TimelinePostMenuContent(
      post: post,
      expanded: expanded,
      previewOnly: previewOnly,
      recommendationFeedback: recommendationFeedback,
      shownTranslation: translationSnapshot.shownTranslation,
      copyableFocalTranslation: translationSnapshot.copyableFocalTranslation,
      canTranslate: translationSnapshot.canTranslate,
      translation: translation,
      menuState: menuState)
  }
}

/// Measures content width only outside a collection container (long-press preview, appearance
/// settings preview, or standalone test harnesses); hosted collection cells receive their exact
/// container width directly from `TimelineCollectionViewController`.
private struct PostPreviewWidthMeasurement: ViewModifier {
  let enabled: Bool
  let width: CGFloat
  let estimatedWidth: CGFloat
  let needsWidth: (CGFloat) -> Bool
  @Binding var measuredWidth: CGFloat?

  func body(content: Content) -> some View {
    if enabled {
      content.onGeometryChange(
        for: CGFloat.self,
        of: { $0.size.width },
        action: { measured in
          let next = max(1, measured)
          guard abs(width - next) > 0.5, needsWidth(next) else { return }
          measuredWidth = abs(estimatedWidth - next) <= 0.5 ? nil : next
        })
    } else {
      content
    }
  }
}

/// Keeps `@Environment(\.dismiss)` out of normal timeline rows so unrelated sheet presentations
/// do not invalidate every visible `TimelinePostView`.
private struct DeletedPostBackButton: View {
  @Environment(\.dismiss) private var dismiss
  @Environment(\.postContext.dismissPage) private var dismissPage

  var body: some View {
    Button {
      if let dismissPage { dismissPage() } else { dismiss() }
    } label: {
      Text("Back").minimumTapTarget()
    }
    .accessibilityIdentifier("deleted-post-back")
  }
}
