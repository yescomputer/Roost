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
  /// A preview of a row as the list shows it (the long-press preview): it reads the row's own
  /// translation from the page's row state without driving it, so a translated row previews
  /// translated.
  var mirrorsRow = false
  var recommendationFeedback: PostRecommendationFeedback? = nil
  let openMedia: (Media, Bool) -> Void
  var zoomScope: ReadingZoomScope? = nil
  var entry: EntryIdentity? = nil
  var child: String? = nil
  var rowStateItem: TimelineRowStateKey.Item? = nil
  var conversationConnection: TimelineConversationConnection = .none
  /// A post pinned to the top of its author's profile says so above its header.
  var pinned = false
  /// The post a post page is about; a reply to it needs no "Replying to" line.
  var focalPostID: String? = nil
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
  /// The row's own translation for a preview that mirrors it (`mirrorsRow`).
  var mirroredTranslation: PostTranslationModel? {
    guard mirrorsRow, let rowState, let postStateKey else { return nil }
    return rowState.existingTranslation(for: postStateKey)
  }
  var sharedTranslation: PostTranslationModel? {
    guard expanded, let focalTranslation,
      focalTranslation.owner == post.owner, focalTranslation.post == post.id
    else { return nil }
    return focalTranslation.model
  }
  var translation: PostTranslationModel {
    if let sharedTranslation { return sharedTranslation }
    if let mirroredTranslation { return mirroredTranslation }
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
  func revealMediaWarning(byReader: Bool = true) {
    if let activeRowState, let postStateKey {
      activeRowState.setMediaWarningRevealed(true, for: postStateKey, byReader: byReader)
    } else if byReader {
      // Outside a list nothing else moves for it: the media takes the mask's place with motion.
      withAnimation(ReadingStyle.motion(reduced: reduceMotion)) { localRevealedMediaWarning = true }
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
            if pinned {
              PostSocialContextLabel(title: Text("Pinned"), systemImage: "pin")
                .accessibilityIdentifier("post-pinned")
            }
            if let name = post.repostedBy {
              Button {
                if let user = post.repostedByUser { openRoute?.open(.user(.id(user))) }
              } label: {
                PostSocialContextLabel(
                  title: Text("\(name) reposted"), systemImage: "arrow.2.squarepath")
              }.buttonStyle(.plain)
                .disabled(post.repostedByUser == nil).accessibilityIdentifier("post-reposted-by")
            }
            HStack(alignment: .top, spacing: ReadingLayout(density).columnSpacing) {
              // A focused post spans the column: its avatar moves into the header row.
              if showsAvatarColumn, let author = post.author {
                authorAvatar(author)
              }
              PostStage { postContent(translationSnapshot, isDeleting: isDeleting) }
            }
            .overlay(alignment: .topLeading) {
              if showsAvatarColumn, conversationConnection.isConnected {
                TimelineConversationLines(connection: conversationConnection)
              }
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
      // The row's one sign of a deletion under way; the row itself stops taking input. In a
      // timeline it takes the actions' place, so the row does not grow (`postTrailingSections`).
      if isDeleting, expanded { deletingLabel }
      if post.available {
        if post.author != nil || hasPostMenu {
          PostStage { postHeaderRow(translationSnapshot) }
        }
        if let handle = post.replyHandle,
          TimelineConversationLayout.showsReplyingTo(
            post, connection: conversationConnection, focalPostID: focalPostID)
        {
          Text("Replying to @\(handle)").font(typography.metadata).foregroundStyle(.secondary)
        }
        if translationSnapshot.hasTranslationControls, headerTranslation(translationSnapshot) == nil
        {
          PostStage { translationRow(translationSnapshot) }
        }
        if let shown = translationSnapshot.shownBody {
          // The link at the end of the text hangs a little below it, where the action bar's
          // targets begin: there the link wins, so a tap meant for it is never a write.
          PostStage { postBodyText(shown) }
            .id(translationSnapshot.shownTranslation?.text)
            .transition(Self.translationSwap).zIndex(1)
        }
        if let bilingual = translationSnapshot.bilingualTranslatedBody {
          PostStage { bilingualTranslationBlock(bilingual) }
            .id(translationSnapshot.shownTranslation?.text)
            .transition(Self.translationSwap).zIndex(1)
        }
        if let disclosure = post.disclosure { PostDisclosureLabels(disclosure: disclosure) }
        if canOpenEditHistory {
          PostStage { readingActions }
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
        PostUnavailableLabel(
          title: post.deletedByYou ? "You deleted this post" : "This post is unavailable"
        )
        .frame(minHeight: ReadingStyle.minimumTap, alignment: .leading)
        .accessibilityIdentifier(expanded ? "post-detail" : "timeline-post")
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
          .font(typography.metadata).foregroundStyle(.secondary)
          .accessibilityIdentifier("post-version-time")
      }
    } else if expanded {
      PostStage { detailFooter }
    } else {
      // The bar's 44 pt targets take up the row's spacing above and below them instead of
      // adding to it; they still stop at the text's last line and at the row's edge.
      let deleting = deletion?.isPending(post) == true
      PostActionBar(
        post: post, mode: previewOnly ? .preview : .interactive, dimsPreview: !vividPreview
      )
      .opacity(deleting ? 0 : 1)
      .overlay(alignment: .leading) { if deleting { deletingLabel } }
      .padding(.top, -PostRowMetrics.actionBarTopOverlap(density: density))
      .padding(.bottom, -PostRowMetrics.actionBarBottomOverlap(density: density))
    }
  }

  private var deletingLabel: some View {
    HStack(spacing: ReadingStyle.inlineGap) {
      ProgressView()
      Text("Deleting…")
    }
    .font(typography.metadata).foregroundStyle(.secondary)
    .accessibilityElement(children: .combine)
    .accessibilityIdentifier("post-deleting")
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
      .padding(
        .trailing, PostRowMetrics.headerMenuTrailingReservation(showsHeaderMenu: showsHeaderMenu)
      )
      .overlay(alignment: .trailing) {
        if showsHeaderMenu { headerPostMenu(translationSnapshot) }
      }
      // The line from the post it replies to ends above the avatar, as in a row.
      .overlay(alignment: .topLeading) {
        if conversationConnection.connectsAbove || conversationConnection.hasGapAbove {
          TimelineConversationLines(connection: conversationConnection, below: false)
        }
      }
    } else if let author = post.author, !dynamicType.isAccessibilitySize {
      // As on X, one line: "Name ✓ @handle · 2h". The handle truncates before the name and
      // the time never does.
      HStack(alignment: .firstTextBaseline, spacing: PostRowMetrics.headerNameBadgeSpacing) {
        if previewOnly {
          inlineAuthorText(author)
        } else {
          authorRouteLink(author) {
            inlineAuthorText(author)
          }.buttonStyle(.plain).pointerHighlight().accessibilityIdentifier("post-author")
        }
        if let date = post.createdAt, !post.readOnlyHistory {
          PostTimeSuffix(date: date)
        }
        if let headerTranslation = headerTranslation(translationSnapshot) {
          PostHeaderTranslationControl(translation: headerTranslation) {
            performHeaderTranslation($0)
          }
        }
        Spacer(minLength: 0)
      }
      // The menu's 44 pt target hangs from the row's top edge instead of setting its height;
      // the row keeps room for the visible glyph.
      .padding(
        .trailing, PostRowMetrics.headerMenuTrailingReservation(showsHeaderMenu: showsHeaderMenu)
      )
      .overlay(alignment: .topTrailing) {
        if showsHeaderMenu { headerPostMenu(translationSnapshot) }
      }
    } else if let author = post.author {
      // Accessibility sizes stack the author row, so names wrap by words, not syllables.
      VStack(alignment: .leading, spacing: ReadingLayout(density).componentSpacing) {
        HStack {
          authorAvatar(author)
          Spacer()
        }
        // The menu's target hangs over the avatar's line instead of setting its height.
        .overlay(alignment: .trailing) {
          if hasPostMenu { headerPostMenu(translationSnapshot) }
        }
        if previewOnly {
          authorLabel(author)
        } else {
          authorRouteLink(author) {
            authorLabel(author)
          }.buttonStyle(.plain).pointerHighlight().accessibilityIdentifier("post-author")
        }
        if let date = post.createdAt, !expanded, !post.readOnlyHistory {
          ReadingDate(date: date).font(typography.metadata).foregroundStyle(.secondary)
        }
      }
    } else if hasPostMenu {
      HStack {
        Spacer()
        headerPostMenu(translationSnapshot)
      }
    }
  }

  @ViewBuilder func postBodyText(_ shown: ReadingBody) -> some View {
    let size = expanded ? typography.detailSize : typography.bodySize
    let spacing = CGFloat(display.lineHeight.spacing(size: Double(size), cjk: shown.script.cjk))
    let limit = bodyLayout.lineLimit(revealed: showingFullText)
    let showMoreTitle = String(localized: "Show more")
    let tailMetrics: PostBodyTail.Metrics? =
      limit != nil
      ? PostBodyTail.Metrics(
        link: ReadingActionButton.titleWidth(showMoreTitle, size: size),
        ellipsis: ReadingActionButton.titleWidth(PostBodyTail.mark, size: size),
        gap: (size / 4).rounded())
      : nil
    let layout = PostTextLayoutCache.shared.layout(
      attributed: shown.text,
      width: max(1, width),
      fontSize: size,
      lineSpacing: spacing,
      lineLimit: limit,
      defaultRightToLeft: shown.script.rightToLeft,
      tailMetrics: tailMetrics)

    PostBodyTextView(
      layout: layout,
      attributed: shown.text,
      showMoreTitle: limit != nil ? showMoreTitle : nil,
      showMoreIdentifier: limit != nil ? "post-expand" : nil,
      onExpand: limit != nil ? { toggleFullText() } : nil,
      selectable: expanded || post.readOnlyHistory,
      interactive: !previewOnly,
      accessibilityIdentifier: expanded ? "post-detail" : "timeline-post"
    )
    .onTextTap(expanded || post.readOnlyHistory ? nil : { openPost() })
    if bodyLayout.canCollapse, showingFullText, layout.lines.count > bodyLayout.lines {
      // Under the whole text the link has a row; its target takes up the spacing above it, and
      // the action bar takes up the spacing below.
      ReadingActionButton(title: expansionTitle, identifier: "post-expand", titleSize: size) {
        toggleFullText()
      }
      .buttonStyle(.plain)
      .padding(.top, -ReadingLayout(density).componentSpacing)
      .transition(.identity)
    }
  }
  /// A translation arriving or going swaps the text in place: the text crossfades on its own
  /// animation while the row's height changes at once, as the native row's does, and the list
  /// keeps what is on screen in place.
  static var translationSwap: some Transition { .opacity.animation(ReadingStyle.fade) }

  func toggleFullText() {
    let next = !showingFullText
    if activeRowState != nil, postStateKey != nil {
      // The list moves the row and the rows below (`applyRowHeightChange`).
      setShowingFullText(next)
    } else {
      withAnimation(ReadingStyle.motion(reduced: reduceMotion)) { setShowingFullText(next) }
    }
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

  func postQuoteSection(_ quote: QuoteRowModel) -> some View {
    TimelineQuoteCard(
      quote: quote, owner: post.owner, images: images, environment: environment,
      availableWidth: width, previewOnly: previewOnly, history: post.readOnlyHistory,
      allowsAutomatic: post.allowsQuote(in: focalTranslation, preferences: preferences),
      reply: post.isTranslationReply(in: focalTranslation),
      mirrorsRow: mirrorsRow, rowStateItem: resolvedRowStateItem,
      openQuote: { openQuote($0) })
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
        if shouldAutoRevealMediaWarning { revealMediaWarning(byReader: false) }
      }
      .disabled((previewOnly && !vividPreview) || isDeleting)
      .allowsHitTesting(!previewOnly && !isDeleting)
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
      .readingContextMenu {
        if !post.readOnlyHistory, !previewOnly { postMenuContent(translationSnapshot) }
      } preview: {
        TimelinePostView(
          post: post, images: images, environment: environment, previewOnly: true,
          vividPreview: true, mirrorsRow: true, openMedia: { _, _ in },
          rowStateItem: resolvedRowStateItem
        )
        // The row as it reads in the list, inset by the page margin, up to a phone's width.
        .padding(ReadingStyle.pageInset)
        .frame(
          width: min(
            Self.contextPreviewMaximumWidth,
            width + ReadingStyle.avatar + ReadingLayout(density).columnSpacing + 2
              * ReadingStyle.pageInset),
          alignment: .leading
        )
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
          pageOwned: sharedTranslation != nil,
          enabled: section != .articleTail && mirroredTranslation == nil))
  }
  /// A timeline row's avatar sits in a column of its own beside the content.
  var showsAvatarColumn: Bool {
    post.available && post.author != nil && !dynamicType.isAccessibilitySize && !expanded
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
    VStack(alignment: .leading, spacing: ReadingStyle.lineGap) {
      HStack(spacing: PostRowMetrics.headerNameBadgeSpacing) {
        Text(author.name).font(typography.name)
          .lineLimit(dynamicType.isAccessibilitySize ? nil : 1)
        if author.verified == true, preferences?.showVerificationBadge != false {
          Image(systemName: "checkmark.seal.fill")
            .font(typography.caption)
            .foregroundStyle(ReadingStyle.verifiedBadge)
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
  func inlineAuthorText(_ author: UserRowModel) -> some View {
    PostAuthorNameLine(
      name: author.name,
      verified: author.verified == true && preferences?.showVerificationBadge != false,
      handle: preferences?.showAuthorHandle != false ? author.username : nil)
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
  /// A quoted post pushes as every post does, from a native row or a hosted one alike (as on
  /// X); only media zooms out of its tile.
  func openQuote(_ id: PostIdentity) {
    openRoute?.open(.post(id))
  }
  nonisolated enum QuoteBody: Equatable { case unavailable, text, none }
  /// Only a quote X could not show is unavailable; an available one may have no text at all.
  nonisolated static func quoteBody(available: Bool, text: AttributedString?) -> QuoteBody {
    guard available else { return .unavailable }
    return text?.characters.isEmpty == false ? .text : .none
  }
  static let fallbackWidth: CGFloat = PostRowMetrics.fallbackContentWidth
  /// A long-press preview is never wider than a large phone's column.
  static let contextPreviewMaximumWidth: CGFloat = 440
  static let quoteAvatar: CGFloat = PostQuoteGeometry.avatar
  static let quoteThumbnail: CGFloat = PostQuoteGeometry.thumbnail
  static let quoteMediaHeight: CGFloat = PostQuoteGeometry.mediaHeight
  /// Computes the content column width from the collection container width, matching
  /// `TimelineRowView` padding, reading-width cap, and the optional avatar gutter.
  /// Falls back to `fallbackWidth` in previews or standalone views without a container width.
  static func estimatedContentWidth(
    containerWidth: CGFloat?, hasAvatarColumn: Bool, density: ReadingDensity,
    previewOnly: Bool = false
  ) -> CGFloat {
    PostRowMetrics.contentWidth(
      containerWidth: containerWidth, hasAvatarColumn: hasAvatarColumn, density: density,
      previewOnly: previewOnly)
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
  @Binding var measuredWidth: CGFloat?

  func body(content: Content) -> some View {
    if enabled {
      content.onGeometryChange(
        for: CGFloat.self,
        of: { $0.size.width },
        action: { measured in
          let next = max(1, measured)
          guard abs(width - next) > 0.5 else { return }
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
