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
    var hostedItemID: TimelineListItemID?
    var hostedVisibility: TimelineHostedCellVisibility?
    var configuredEnvironmentGeneration: UInt64 = 0

    override func prepareForReuse() {
      super.prepareForReuse()
      hostedVisibility?.endDisplay()
      hostedVisibility = nil
      hostedItemID = nil
      configuredEnvironmentGeneration = 0
    }

    override func preferredLayoutAttributesFitting(
      _ layoutAttributes: UICollectionViewLayoutAttributes
    ) -> UICollectionViewLayoutAttributes {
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
      var section: TimelineRowSection = .full
    }

    struct SectionControlsPayload {
      let content: AnyView
      let surface: TimelineScrollSurfaceState
    }

    struct LocalSearchHeaderPayload {
      let isBookmarks: Bool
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

    case ownerHeader(AnyView)
    case sectionControls(SectionControlsPayload)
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
    case emptyState(EmptyStatePayload)
    case appendContinuation(AppendContinuationPayload)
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
    let zoomNamespace: Namespace.ID
    let onReveal: @MainActor (String) -> Void
    let onOpenMedia:
      @MainActor (PostRowModel, Media, ReadingZoomSource?, MediaPlaybackPlacement?, Bool) -> Void
    let onOpenPreheatedMedia: @MainActor (PostRowModel, Media, Bool) -> Void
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
      case .ownerHeader(let header):
        header
          .padding(.top, ReadingStyle.rowTop)
          .readingColumn()

      case .sectionControls(let payload):
        TimelineHostedSectionControlsCellView(
          content: payload.content, surface: payload.surface)

      case .localSearchHeader(let payload):
        Group {
          if payload.isBookmarks {
            Text(
              "\(payload.matchingCount) of \(payload.loadedCount) loaded bookmarks")
          } else {
            Text(
              "\(payload.matchingCount) of \(payload.loadedCount) loaded community posts")
          }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.vertical)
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
          zoomNamespace: dependencies.zoomNamespace,
          revealedPosts: payload.revealedPosts,
          loads: payload.loads,
          readStartedAt: payload.readStartedAt,
          canReadEarlier: payload.canReadEarlier,
          windowLoading: payload.windowLoading,
          showsWindowGaps: payload.showsWindowGaps,
          sectionControls: nil,
          localSearchControls: nil,
          mediaGrid: false,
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
        VStack(alignment: .leading, spacing: 0) {
          TimelinePostView(
            post: payload.post,
            images: dependencies.images,
            environment: dependencies.mediaEnvironment,
            expanded: true,
            section: payload.section,
            openMedia: { media, revealed in
              dependencies.onOpenPreheatedMedia(payload.post, media, revealed)
            },
            zoomScope: dependencies.zoomScope,
            zoomNamespace: dependencies.zoomNamespace,
            rowStateItem: .focal(dependencies.query, dependencies.account)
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
        TimelineArticleBlockCellView(
          post: payload.post,
          block: payload.block,
          rendered: payload.rendered,
          focused: payload.focused,
          images: dependencies.images,
          environment: dependencies.mediaEnvironment,
          entry: payload.entry,
          child: payload.child,
          rowStateItem: payload.rowStateItem,
          openMedia: { media, revealed in
            if let entry = payload.entry, let child = payload.child {
              dependencies.onOpenMedia(
                payload.post, media, nil,
                payload.post.id.map {
                  MediaPlaybackPlacement(entry: entry, child: child, post: $0)
                },
                revealed)
            } else {
              dependencies.onOpenPreheatedMedia(payload.post, media, revealed)
            }
          })

      case .deletedPostDetail:
        DeletedPostDetail()
          .frame(maxWidth: .infinity, minHeight: max(200, visibleViewportHeight))

      case .publishedReplyNotice(let reply):
        Button {
          dependencies.onOpenPublishedReply(reply)
        } label: {
          HStack {
            Text("Your reply was published")
            Spacer(minLength: 0)
            Text("View post")
          }.minimumTapTarget()
        }
        .readingColumn()
        .accessibilityIdentifier("published-reply-link")

      case .inlineLoading:
        DelayedLoadingIndicator()

      case .inlineRetry(let payload):
        VStack(alignment: .leading, spacing: ReadingStyle.columnSpacing) {
          Label(TimelineFailureLabel.key(payload.failure), systemImage: "exclamationmark.circle")
            .font(.footnote).foregroundStyle(.secondary)
            .accessibilityIdentifier("timeline-failure")
          Button {
            dependencies.onRetryRefresh()
          } label: {
            Text("Retry").minimumTapTarget()
          }
          .buttonStyle(.bordered)
          .disabled(payload.disabled)
          .accessibilityIdentifier("timeline-retry")
        }
        .padding(.vertical, 16)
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
          fillsAvailableHeight: false,
          verticalPaddingWhenCompact: !payload.fillsAvailableHeight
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
        .padding(.vertical)
        .readingColumn()

      case .laterWindow(let disabled):
        Button("Load later results", action: dependencies.onLoadLaterWindow)
          .buttonStyle(.bordered)
          .frame(maxWidth: .infinity)
          .padding(.vertical)
          .readingColumn()
          .disabled(disabled)
          .accessibilityIdentifier("timeline-later-window")

      case .postInteractionVisibility:
        Text(
          "X returns visible results. Private, restricted or unindexed results may be omitted."
        )
        .font(.footnote)
        .foregroundStyle(.secondary)
        .padding(.vertical)
        .readingColumn()
        .accessibilityIdentifier("post-interaction-visibility")
      }
    }
  }

  /// Leaf cell view for inline section controls (such as news-story tabs) so observing
  /// `surface.sectionControlsPinned` hides the inline duplicate without invalidating the page.
  private struct TimelineHostedSectionControlsCellView: View {
    let content: AnyView
    let surface: TimelineScrollSurfaceState

    var body: some View {
      content
        .padding(.vertical)
        .readingColumn()
        .opacity(surface.sectionControlsPinned ? 0 : 1)
        .allowsHitTesting(!surface.sectionControlsPinned)
        .accessibilityHidden(surface.sectionControlsPinned)
    }
  }
#endif
