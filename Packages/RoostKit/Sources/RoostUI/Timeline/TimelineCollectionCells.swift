#if canImport(UIKit)
  import Foundation
  import RoostDomain
  import RoostIdentity
  import RoostMedia
  import SwiftUI
  import UIKit

  /// Concrete cell subclass carrying per-cell identity and controller-driven visibility so
  /// `didEndDisplaying` and `prepareForReuse` terminate exposure and playback deterministically
  /// without relying on index paths that may have shifted after a diffable snapshot update.
  @MainActor
  final class TimelineHostedCollectionCell: UICollectionViewCell {
    weak var detailBody: ReadingBodyTextView?
    weak var detailTranslation: ReadingBodyTextView?
    var hostedItemID: TimelineListItemID?
    var hostedVisibility: TimelineHostedCellVisibility?
    var configuredEnvironmentGeneration: UInt64 = 0
    var onPrepareForReuseItem: ((TimelineListItemID) -> Void)?
    var feedbackRestoreObserver: (() -> Void)?
    weak var metricsController: TimelineCollectionViewController?

    override func updateProperties() {
      super.updateProperties()
      feedbackRestoreObserver?()
    }

    override func prepareForReuse() {
      super.prepareForReuse()
      clipsToBounds = false
      let previousItemID = hostedItemID
      hostedVisibility?.endDisplay()
      if let previousItemID {
        onPrepareForReuseItem?(previousItemID)
      }
      hostedVisibility = nil
      hostedItemID = nil
      detailBody = nil
      detailTranslation = nil
      onPrepareForReuseItem = nil
      feedbackRestoreObserver = nil
      configuredEnvironmentGeneration = 0
    }

    override func preferredLayoutAttributesFitting(
      _ layoutAttributes: UICollectionViewLayoutAttributes
    ) -> UICollectionViewLayoutAttributes {
      metricsController?.recordSelfSizingMeasurement()
      let targetWidth = layoutAttributes.size.width
      guard targetWidth > 0 else {
        return super.preferredLayoutAttributesFitting(layoutAttributes)
      }
      let attrs = layoutAttributes.copy() as? UICollectionViewLayoutAttributes ?? layoutAttributes
      let fitted = contentView.systemLayoutSizeFitting(
        CGSize(width: targetWidth, height: UIView.layoutFittingCompressedSize.height),
        withHorizontalFittingPriority: .required,
        verticalFittingPriority: .fittingSizeLevel)
      if fitted.height.isFinite, fitted.height > 0 {
        attrs.size = CGSize(width: targetWidth, height: ceil(fitted.height))
      }
      return attrs
    }
  }

  /// Concrete supplementary view hosting the single sticky section controls bar via
  /// `UIHostingConfiguration` so controls update in-place without duplicating SwiftUI views.
  @MainActor
  final class TimelineHostedSupplementaryView: UICollectionReusableView {
    private var hostedView: (any UIView & UIContentView)?
    /// The page colour above the pinned controls, up to the screen's top: rows leaving under
    /// them would otherwise show again behind the status bar once the navigation bar has gone.
    private let backdrop = UIView()
    private static let backdropHeight: CGFloat = 400
    var configuredEnvironmentGeneration: UInt64 = 0
    var configuredToken: AnyHashable?

    override init(frame: CGRect) {
      super.init(frame: frame)
      clipsToBounds = false
      backdrop.isHidden = true
      backdrop.isUserInteractionEnabled = false
      addSubview(backdrop)
    }

    override func layoutSubviews() {
      super.layoutSubviews()
      backdrop.frame = CGRect(
        x: 0, y: -Self.backdropHeight, width: bounds.width, height: Self.backdropHeight)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
      fatalError("init(coder:) has not been implemented")
    }

    /// Pinned, the controls stand on the page color, so rows passing under controls without a
    /// surface of their own (Explore's section menu is plain text) never show through them;
    /// scrolled with the posts they stay clear. They live inside the list, so they must not join
    /// its scroll edge effect: the effect is drawn over the list's content and blurred them.
    /// `page` is that color (nil: the system background).
    func setPinned(_ pinned: Bool, page: UIColor? = nil) {
      let fill: UIColor = pinned ? (page ?? .systemBackground) : .clear
      if backgroundColor != fill { backgroundColor = fill }
      if backdrop.backgroundColor != fill { backdrop.backgroundColor = fill }
      if backdrop.isHidden == pinned { backdrop.isHidden = !pinned }
    }

    func apply(configuration: any UIContentConfiguration) {
      if let hostedView {
        hostedView.configuration = configuration
      } else {
        let view = configuration.makeContentView()
        view.backgroundColor = .clear
        view.translatesAutoresizingMaskIntoConstraints = false
        addSubview(view)
        NSLayoutConstraint.activate([
          view.topAnchor.constraint(equalTo: topAnchor),
          view.leadingAnchor.constraint(equalTo: leadingAnchor),
          view.trailingAnchor.constraint(equalTo: trailingAnchor),
          view.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        hostedView = view
      }
    }

    func measureHeight(forWidth width: CGFloat) -> CGFloat? {
      guard width > 0 else { return nil }
      let fitted = systemLayoutSizeFitting(
        CGSize(width: width, height: UIView.layoutFittingCompressedSize.height),
        withHorizontalFittingPriority: .required,
        verticalFittingPriority: .fittingSizeLevel)
      guard fitted.height.isFinite, fitted.height > 0 else { return nil }
      return ceil(fitted.height)
    }

    override func prepareForReuse() {
      super.prepareForReuse()
      configuredEnvironmentGeneration = 0
      configuredToken = nil
      setPinned(false)
    }

    override func preferredLayoutAttributesFitting(
      _ layoutAttributes: UICollectionViewLayoutAttributes
    ) -> UICollectionViewLayoutAttributes {
      let targetWidth = layoutAttributes.size.width
      guard targetWidth > 0 else {
        return super.preferredLayoutAttributesFitting(layoutAttributes)
      }
      let attrs = layoutAttributes.copy() as? UICollectionViewLayoutAttributes ?? layoutAttributes
      if let height = measureHeight(forWidth: targetWidth) {
        attrs.size = CGSize(width: targetWidth, height: height)
      }
      return attrs
    }
  }

  /// Concrete payload for every item rendered inside the single `UICollectionView`.
  /// Avoids `AnyView` wrapping of timeline rows.
  @MainActor
  enum TimelineListItemContent {
    struct RowPayload {
      let row: TimelineEntryRow
      let version: UUID
      let focused: Bool
      let revealedPosts: Set<String>
      let loads: [LoadDirection: DirectionLoadState]
      let readStartedAt: ContinuousClock.Instant?
      let canReadEarlier: Bool
      let windowLoading: Bool
      var showsWindowGaps: Bool = true
      var mediaGrid: Bool = false
      var section: TimelineRowSection = .full

      func differsOnlyInPostInteractionState(from other: Self) -> Bool {
        guard focused == other.focused,
          revealedPosts == other.revealedPosts,
          loads == other.loads,
          readStartedAt == other.readStartedAt,
          canReadEarlier == other.canReadEarlier,
          windowLoading == other.windowLoading,
          showsWindowGaps == other.showsWindowGaps,
          mediaGrid == other.mediaGrid,
          section == other.section,
          row.id == other.row.id,
          row.pinned == other.row.pinned,
          row.moduleTitle == other.row.moduleTitle,
          row.children.count == 1,
          other.row.children.count == 1,
          let oldChild = row.renderingChildren.first,
          let newChild = other.row.renderingChildren.first,
          oldChild.child.id == newChild.child.id,
          oldChild.occurrence == newChild.occurrence,
          case .post(let oldPost) = oldChild.child.content,
          case .post(let newPost) = newChild.child.content
        else { return false }
        return oldPost.differsOnlyInInteractionState(from: newPost)
      }
    }

    struct CommunityHeaderPayload {
      let community: CommunitySummary
      let readStartedAt: ContinuousClock.Instant?
    }

    struct CommunitySearchBarPayload {
      let placeholder: String
      let scope: String
    }

    struct ListEmptyPostsPayload {
      let listID: String
      let empty: ListTimelineEmptyState
    }

    struct ProfileEmptySectionPayload {
      let title: LocalizedStringKey
      let systemImage: String
    }

    struct LocalSearchHeaderPayload {
      let timeline: TimelineKind
      let matchingCount: Int
      let loadedCount: Int
    }

    struct EarlierWindowFallbackPayload {
      let canReadEarlier: Bool
      let isLoading: Bool
    }

    struct PreheatedFocalPayload {
      let post: PostRowModel
      let density: ReadingDensity
      var section: TimelinePostSection = .full
    }

    struct ArticleBlockPayload {
      let post: PostRowModel
      let block: ArticleBlock
      let rendered: RenderedArticleBlockText
      let focused: Bool
      let entry: EntryIdentity?
      let child: String?
      let rowStateItem: TimelineRowStateKey.Item
    }

    struct InlineRetryPayload {
      let failure: TimelineFailure
      let disabled: Bool
    }

    struct EmptyStatePayload {
      let query: QueryIdentity
      let pagePhase: TimelinePagePhase
      let postDeleted: Bool
      let refreshing: Bool
      let searching: Bool
      let refreshFailure: TimelineFailure?
      let listDeleted: Bool
      let entriesRemain: Bool
      let followingCount: Int?
      let hasFilteredReplies: Bool
      let retryDisabled: Bool
      let createList: (() -> Void)?
      let listCreationDisabled: Bool
      let fillsAvailableHeight: Bool
      let minHeight: CGFloat
    }

    struct AppendContinuationPayload {
      let state: DirectionLoadState?
      let title: LocalizedStringKey
      let disabled: Bool
    }

    case retainedFeedback(FeedbackPosition)
    case ownerHeader(AnyView)
    case localSearchCommunityHeader(CommunityHeaderPayload)
    case communityLocalSearchControls(CommunitySearchBarPayload)
    case localSearchHeader(LocalSearchHeaderPayload)
    case earlierWindowFallback(EarlierWindowFallbackPayload)
    case row(RowPayload)
    case preheatedFocal(PreheatedFocalPayload)
    case articleBlock(ArticleBlockPayload)
    case deletedPostDetail
    case publishedReplyNotice(PostIdentity)
    case inlineLoading
    case inlineRetry(InlineRetryPayload)
    case detailEmptyReplies(DetailRepliesEmptyState)
    case listEmptyPosts(ListEmptyPostsPayload)
    case profileEmptySection(ProfileEmptySectionPayload)
    case emptyState(EmptyStatePayload)
    case appendContinuation(AppendContinuationPayload)
    case loadedFilterStatus(LoadedPostFilterStatusPayload)
    case laterWindow(disabled: Bool)
    case postInteractionVisibility
  }

  /// Shared callbacks and immutable dependencies needed to configure hosted cells without retaining
  /// the SwiftUI `TimelinePageView` struct.
  @MainActor
  struct TimelineHostedCellDependencies {
    let query: QueryIdentity
    let account: AccountRef
    let model: TimelinePageModel
    let renderingID: UUID
    let images: any ImageLoading
    let mediaEnvironment: MediaEnvironment
    let zoomScope: ReadingZoomScope
    let onReveal: @MainActor (String) -> Void
    let onOpenMedia:
      @MainActor (PostRowModel, Media, GalleryZoomOrigin?, MediaPlaybackPlacement?, Bool) -> Void
    let onOpenPreheatedMedia: @MainActor (PostRowModel, Media, GalleryZoomOrigin?, Bool) -> Void
    let onOpenPublishedReply: @MainActor (PostIdentity) -> Void
    let onRetryRefresh: @MainActor () -> Void
    let onLoadOlder: @MainActor () -> Void
    let onLoadEarlierWindow: @MainActor () -> Void
    let onLoadLaterWindow: @MainActor () -> Void
    let onRecordStackDepth: @MainActor (String) -> Void
  }

  /// Concrete SwiftUI root view hosted inside `UIHostingConfiguration`.
  /// Carries `.id(itemID)` so in-place cell reconfigurations never bleed SwiftUI `@State` across
  /// different items.
  struct TimelineHostedItemRootView: View {
    let itemID: TimelineListItemID
    let content: TimelineListItemContent
    let dependencies: TimelineHostedCellDependencies
    let environment: TimelineHostedEnvironment
    let visibleViewportHeight: CGFloat

    var body: some View {
      let _ = dependencies.onRecordStackDepth("TimelinePageView.HostedCell")
      itemBody
        .frame(maxWidth: .infinity, alignment: .leading)
        .id(itemID)
        .modifier(TimelineHostedEnvironmentModifier(values: environment))
    }

    @ViewBuilder
    private var itemBody: some View {
      switch content {
      case .retainedFeedback(let position):
        if let feedback = environment.postActions.timelineFeedback {
          TimelineFeedbackControls(position: position, model: feedback)
            .padding(.vertical, ReadingStyle.rowTop)
            .readingColumn()
            .accessibilityIdentifier("feedback-retained-undo")
        }

      case .ownerHeader(let header):
        header
          .padding(.top, ReadingStyle.rowTop)
          .readingColumn()

      case .localSearchCommunityHeader(let payload):
        CommunityHeaderView(
          community: payload.community, owner: dependencies.account,
          readStartedAt: payload.readStartedAt, images: dependencies.images,
          environment: dependencies.mediaEnvironment
        )
        .padding(.top, ReadingStyle.rowTop)
        .readingColumn()

      case .communityLocalSearchControls(let payload):
        TimelineHostedCommunitySearchBar(
          model: dependencies.model,
          placeholder: payload.placeholder,
          scope: payload.scope
        )
        .padding(.top, ReadingStyle.rowTop)
        .readingColumn()

      case .localSearchHeader(let payload):
        Group {
          if payload.timeline == .bookmarks {
            Text(
              "\(payload.matchingCount) of \(payload.loadedCount) loaded bookmarks")
          } else if payload.timeline == .likes {
            Text(
              "\(payload.matchingCount) of \(payload.loadedCount) loaded liked posts")
          } else {
            Text(
              "\(payload.matchingCount) of \(payload.loadedCount) loaded community posts")
          }
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, minHeight: ReadingStyle.minimumTap)
        .padding(.vertical, ReadingStyle.rowTop)
        .readingColumn()

      case .earlierWindowFallback(let payload):
        TimelineWindowGapView(
          canReadEarlier: payload.canReadEarlier,
          isLoading: payload.isLoading,
          load: dependencies.onLoadEarlierWindow
        )
        .readingColumn()

      case .row(let payload):
        TimelineRowView(
          row: payload.row,
          version: payload.version,
          focused: payload.focused,
          query: dependencies.query,
          account: dependencies.account,
          model: dependencies.model,
          renderingID: dependencies.renderingID,
          images: dependencies.images,
          environment: dependencies.mediaEnvironment,
          scope: dependencies.zoomScope,
          revealedPosts: payload.revealedPosts,
          loads: payload.loads,
          readStartedAt: payload.readStartedAt,
          canReadEarlier: payload.canReadEarlier,
          windowLoading: payload.windowLoading,
          showsWindowGaps: payload.showsWindowGaps,
          mediaGrid: payload.mediaGrid,
          section: payload.section,
          reveal: dependencies.onReveal,
          openMedia: dependencies.onOpenMedia
        )
        .equatable()

      case .preheatedFocal(let payload):
        let layout = ReadingLayout(payload.density)
        let topPadding: CGFloat = {
          switch payload.section {
          case .full, .articleHeader: return layout.rowTop
          case .articleTail:
            return payload.post.article.map(ArticleFooterView.hasContent(for:)) == true ? 8 : 0
          }
        }()
        let bottomPadding: CGFloat = payload.section == .articleHeader ? 8 : layout.rowBottom
        let preheatedEntry = payload.post.id.map {
          EntryIdentity(query: dependencies.query, entryID: $0.postID)
        }
        let preheatedChild = payload.post.id?.postID
        let focalStateItem = TimelineRowStateKey.Item.focal(
          dependencies.query, dependencies.account)
        let preheatedOrigin: GalleryZoomOrigin? = {
          guard let postID = payload.post.id, let preheatedEntry, let preheatedChild else {
            return nil
          }
          return GalleryZoomOrigin(
            page: dependencies.zoomScope.id,
            owner: payload.post.owner,
            entry: preheatedEntry,
            child: preheatedChild,
            post: postID,
            rowStateKey: TimelineRowStateKey(item: focalStateItem, placement: .post(postID)),
            carouselMediaIDs: payload.post.media.map(\.id),
            scope: dependencies.zoomScope)
        }()
        VStack(alignment: .leading, spacing: 0) {
          TimelinePostView(
            post: payload.post,
            images: dependencies.images,
            environment: dependencies.mediaEnvironment,
            expanded: true,
            section: payload.section,
            openMedia: { media, revealed in
              dependencies.onOpenPreheatedMedia(payload.post, media, preheatedOrigin, revealed)
            },
            zoomScope: dependencies.zoomScope,
            entry: preheatedEntry,
            child: preheatedChild,
            rowStateItem: focalStateItem
          )
          .padding(.horizontal, ReadingStyle.pageInset)
          .padding(.top, topPadding)
          .padding(.bottom, bottomPadding)
          .frame(maxWidth: ReadingStyle.readingWidth, alignment: .leading)
          .frame(maxWidth: .infinity)
          if payload.section != .articleHeader {
            Divider().frame(maxWidth: ReadingStyle.readingWidth).frame(maxWidth: .infinity)
          }
        }

      case .articleBlock(let payload):
        let effectiveEntry =
          payload.entry
          ?? payload.post.id.map { EntryIdentity(query: dependencies.query, entryID: $0.postID) }
        let effectiveChild = payload.child ?? payload.post.id?.postID
        let blockOrigin: GalleryZoomOrigin? = {
          guard let postID = payload.post.id, let effectiveEntry, let effectiveChild else {
            return nil
          }
          return GalleryZoomOrigin(
            page: dependencies.zoomScope.id,
            owner: payload.post.owner,
            entry: effectiveEntry,
            child: effectiveChild,
            post: postID,
            rowStateKey: TimelineRowStateKey(
              item: payload.rowStateItem, placement: .post(postID)),
            carouselMediaIDs: payload.post.media.map(\.id),
            scope: dependencies.zoomScope)
        }()
        TimelineArticleBlockCellView(
          post: payload.post,
          block: payload.block,
          rendered: payload.rendered,
          focused: payload.focused,
          images: dependencies.images,
          environment: dependencies.mediaEnvironment,
          entry: effectiveEntry,
          child: effectiveChild,
          rowStateItem: payload.rowStateItem,
          zoomScope: dependencies.zoomScope,
          openMedia: { media, revealed in
            if let entry = payload.entry, let child = payload.child {
              dependencies.onOpenMedia(
                payload.post, media, blockOrigin,
                payload.post.id.map {
                  MediaPlaybackPlacement(entry: entry, child: child, post: $0)
                },
                revealed)
            } else {
              dependencies.onOpenPreheatedMedia(payload.post, media, blockOrigin, revealed)
            }
          })

      case .deletedPostDetail:
        DeletedPostDetail()
          .frame(maxWidth: .infinity, minHeight: max(200, visibleViewportHeight))

      case .publishedReplyNotice(let reply):
        // A status with its action: the confirmation reads as one, and only "View post" acts,
        // so only it takes the accent.
        HStack(spacing: ReadingStyle.columnSpacing) {
          StatusRow(tone: .success, Text("Your reply was published"))
          PageStatusBarButton("View post", identifier: "published-reply-link") {
            dependencies.onOpenPublishedReply(reply)
          }
        }
        .frame(minHeight: ReadingStyle.minimumTap)
        .readingColumn()

      case .inlineLoading:
        DelayedLoadingIndicator()

      case .inlineRetry(let payload):
        InlineState(
          failure: Text(TimelineFailureLabel.key(payload.failure)),
          retry: RetryAction(disabled: payload.disabled, identifier: "timeline-retry") {
            dependencies.onRetryRefresh()
          }
        )
        .accessibilityIdentifier("timeline-failure")
        .padding(.vertical, ReadingStyle.rowTop)
        .readingColumn()

      case .detailEmptyReplies(let empty):
        InlineEmptyState(
          title: empty == .noReplies ? "No replies yet" : "No replies to show",
          systemImage: empty == .filtered
            ? "line.3.horizontal.decrease.circle" : "bubble.left.and.bubble.right",
          titleIdentifier: "detail-empty-replies"
        ) {
          Group {
            switch empty {
            case .noReplies: EmptyView()
            case .filtered: Text("Your filters hide the loaded replies.")
            case .notReturned: Text("Some replies may be hidden or unavailable to you.")
            case .partial:
              Text("No visible replies in the loaded portion. More results may be available.")
            }
          }.accessibilityIdentifier("detail-replies-range")
        }
        .readingColumn()

      case .listEmptyPosts(let payload):
        TimelineHostedListEmptyPostsView(listID: payload.listID, empty: payload.empty)

      case .profileEmptySection(let payload):
        PageState(empty: Text(payload.title), systemImage: payload.systemImage)
          .accessibilityIdentifier("profile-empty-section")

      case .emptyState(let payload):
        let resolvedMinHeight =
          visibleViewportHeight > 1 ? visibleViewportHeight : payload.minHeight
        TimelineEmptyStateView(
          query: payload.query,
          pagePhase: payload.pagePhase,
          postDeleted: payload.postDeleted,
          refreshing: payload.refreshing,
          searching: payload.searching,
          refreshFailure: payload.refreshFailure,
          listDeleted: payload.listDeleted,
          entriesRemain: payload.entriesRemain,
          followingCount: payload.followingCount,
          hasFilteredReplies: payload.hasFilteredReplies,
          retry: dependencies.onRetryRefresh,
          retryDisabled: payload.retryDisabled,
          createList: payload.createList,
          listCreationDisabled: payload.listCreationDisabled,
          verticalPadding: !payload.fillsAvailableHeight
        )
        .frame(
          maxWidth: .infinity,
          minHeight: payload.fillsAvailableHeight ? max(200, resolvedMinHeight) : 0,
          alignment: .center)

      case .appendContinuation(let payload):
        TimelineDirectionControl(
          state: payload.state,
          title: payload.title,
          load: dependencies.onLoadOlder
        )
        .disabled(payload.disabled)
        .padding(.vertical, ReadingStyle.rowTop)
        .readingColumn()

      case .loadedFilterStatus(let payload):
        LoadedPostFilterStatusView(payload: payload, resume: dependencies.model.continueFilterScan)
          .padding(.vertical, payload.empty ? 24 : ReadingStyle.rowTop)
          .readingColumn()

      case .laterWindow(let disabled):
        // Centred at 44 pt with the same space around it as the earlier-window and next-page
        // controls, so every paging control in the list lines up.
        Button("Load later results", action: dependencies.onLoadLaterWindow)
          .pagingAction()
          .padding(.vertical, ReadingStyle.rowTop)
          .readingColumn()
          .disabled(disabled)
          .accessibilityIdentifier("timeline-later-window")

      case .postInteractionVisibility:
        Text(
          "X returns visible results. Private, restricted or unindexed results may be omitted."
        )
        .font(.footnote)
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .padding(.vertical, ReadingStyle.rowTop)
        .readingColumn()
        .accessibilityIdentifier("post-interaction-visibility")
      }
    }
  }

  /// Single sticky section-controls root hosted inside `TimelineHostedSupplementaryView`, in a
  /// status bar's column and padding. It keeps one height whether pinned or scrolling and draws
  /// no material when pinned: the supplementary view joins the list's top edge effect instead.
  struct TimelineStickySectionControlsRootView: View {
    let content: AnyView
    let environment: TimelineHostedEnvironment

    var body: some View {
      content
        .pageStatusBarLayout()
        .frame(maxWidth: .infinity)
        .modifier(TimelineHostedEnvironmentModifier(values: environment))
    }
  }

  /// Owns its own `@FocusState` inside the hosted cell graph so community loaded-post search
  /// retains keyboard focus cleanly across entering, typing, and clearing search.
  private struct TimelineHostedCommunitySearchBar: View {
    let model: TimelinePageModel
    let placeholder: String
    let scope: String
    @FocusState private var focused: Bool

    var body: some View {
      LoadedPostSearchBar(
        model: model, bookmarks: false, placeholder: placeholder, scope: scope, focus: $focused)
    }
  }

  private struct TimelineHostedListEmptyPostsView: View {
    let listID: String
    let empty: ListTimelineEmptyState
    @Environment(\.openRoute) private var openRoute

    var body: some View {
      ContentUnavailableView {
        Label("No posts to show", systemImage: "text.bubble")
      } description: {
        switch empty {
        case .addMembers: Text("Add members to see their posts here.")
        case .noPosts: Text("No posts are available in this list.")
        case .filtered: Text("Your filters hide the loaded posts.")
        }
      } actions: {
        if empty == .addMembers {
          if let openRoute {
            Button {
              openRoute.open(.listAddMembers(listID))
            } label: {
              Label("Add members", systemImage: "person.crop.circle.badge.plus")
            }
            .emptyStateAction()
            .accessibilityIdentifier("list-empty-add-members")
          } else {
            NavigationLink(value: AppRoute.listAddMembers(listID)) {
              Label("Add members", systemImage: "person.crop.circle.badge.plus")
            }
            .buttonStyle(.borderedProminent).controlSize(.large)
            .accessibilityIdentifier("list-empty-add-members")
          }
        }
      }
      .accessibilityElement(children: .contain)
      .accessibilityIdentifier("list-empty-posts")
    }
  }
#endif
