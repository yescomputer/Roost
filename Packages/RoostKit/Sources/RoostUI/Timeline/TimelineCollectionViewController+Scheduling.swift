#if canImport(UIKit)
  import CoreGraphics
  import Foundation
  import RoostDomain
  import RoostIdentity
  import RoostMedia
  import SwiftUI
  import UIKit

  extension TimelineCollectionViewController: UICollectionViewDataSourcePrefetching {
    // MARK: - UICollectionViewDataSourcePrefetching

    func collectionView(
      _ collectionView: UICollectionView,
      prefetchItemsAt indexPaths: [IndexPath]
    ) {
      guard isViewLoaded, collectionView.superview === view,
        let input = currentInput, input.isPageVisible,
        collectionView.bounds.width > 0
      else { return }

      var batch: [(itemID: TimelineListItemID, requests: [ImageRequest])] = []
      batch.reserveCapacity(indexPaths.count)
      var seen: Set<TimelineListItemID> = []
      for indexPath in indexPaths {
        guard let itemID = dataSource.itemIdentifier(for: indexPath),
          seen.insert(itemID).inserted
        else { continue }
        let requests = prefetchImageRequests(for: itemID, input: input)
        if !requests.isEmpty {
          batch.append((itemID: itemID, requests: requests))
        }
      }
      guard !batch.isEmpty else { return }
      imagePrefetcher.prefetch(
        items: batch, account: input.account, loader: input.dependencies.images)
    }

    func collectionView(
      _ collectionView: UICollectionView,
      cancelPrefetchingForItemsAt indexPaths: [IndexPath]
    ) {
      guard isViewLoaded else { return }
      var cancelled: [TimelineListItemID] = []
      cancelled.reserveCapacity(indexPaths.count)
      var seen: Set<TimelineListItemID> = []
      for indexPath in indexPaths {
        guard let itemID = dataSource.itemIdentifier(for: indexPath),
          seen.insert(itemID).inserted
        else { continue }
        cancelled.append(itemID)
      }
      guard !cancelled.isEmpty else { return }
      imagePrefetcher.cancel(items: cancelled)
    }

    // MARK: - Prefetch Request Resolution & Lifecycle

    func makeRowImageContext(for input: TimelineCollectionInput) -> TimelineRowImageContext {
      let scale = traitCollection.displayScale > 0 ? traitCollection.displayScale : 2
      let dynamicType = DynamicTypeSize(traitCollection.preferredContentSizeCategory) ?? .large
      let sensitiveSettings = input.environment.readingServices.sensitiveMediaSettings?.settings(
        for: input.account)
      return TimelineRowImageContext(
        containerWidth: collectionView.bounds.width,
        scale: scale,
        density: input.environment.readingDisplay.density,
        imageQuality: input.environment.readingDisplay.imageQuality,
        environment: input.dependencies.mediaEnvironment,
        isAccessibilitySize: dynamicType.isAccessibilitySize,
        sensitiveSettings: sensitiveSettings)
    }

    func prefetchImageRequests(
      for itemID: TimelineListItemID,
      input: TimelineCollectionInput
    ) -> [ImageRequest] {
      guard let content = appliedContents[itemID] else { return [] }
      let context = makeRowImageContext(for: input)
      let rowState = input.environment.postContext.rowState

      switch content {
      case .row(let payload):
        let row = payload.row
        let isFocalRow: Bool = {
          if case .focal = itemID.renderingIdentity { return true }
          return false
        }()
        return TimelineImageRequestPlanner.requests(
          for: row,
          query: input.query,
          account: input.account,
          mediaGrid: payload.mediaGrid,
          section: payload.section,
          revealedPosts: payload.revealedPosts,
          isMediaWarningRevealed: { childID, postID in
            guard let rowState else { return false }
            let item: TimelineRowStateKey.Item =
              isFocalRow
              ? .focal(input.query, input.account) : .entry(row.id, child: childID)
            let key = TimelineRowStateKey(item: item, placement: .post(postID))
            return rowState.existingMediaWarningRevealed(for: key)
          },
          selectedCarouselMedia: { childID, postID in
            guard let rowState else { return nil }
            let item: TimelineRowStateKey.Item =
              isFocalRow
              ? .focal(input.query, input.account) : .entry(row.id, child: childID)
            let key = TimelineRowStateKey(item: item, placement: .post(postID))
            return rowState.existingSelectedMedia(for: key)
          },
          context: context,
          priority: .prefetch)

      case .preheatedFocal(let payload):
        let stateKey = TimelineRowStateKey(
          item: .focal(input.query, input.account), placement: .post(payload.post.id))
        return TimelineImageRequestPlanner.requests(
          for: payload.post,
          expanded: true,
          section: payload.section,
          mediaGrid: false,
          revealedPosts: [],
          mediaWarningRevealed: rowState?.existingMediaWarningRevealed(for: stateKey) ?? false,
          selectedCarouselMedia: rowState?.existingSelectedMedia(for: stateKey),
          context: context,
          priority: .prefetch)

      case .articleBlock(let payload):
        let stateKey = TimelineRowStateKey(
          item: payload.rowStateItem, placement: .post(payload.post.id))
        return TimelineImageRequestPlanner.requests(
          forArticleBlock: payload.block,
          post: payload.post,
          mediaWarningRevealed: rowState?.existingMediaWarningRevealed(for: stateKey) ?? false,
          context: context,
          priority: .prefetch)

      default:
        return []
      }
    }

    func reconcileImagePrefetching(
      for input: TimelineCollectionInput,
      validItems: Set<TimelineListItemID>,
      invalidateAll: Bool
    ) {
      guard input.isPageVisible, collectionView.superview === view else {
        imagePrefetcher.cancelAll()
        return
      }
      if invalidateAll {
        imagePrefetcher.cancelAll()
      } else {
        imagePrefetcher.reconcile(
          validItems: validItems, account: input.account, loader: input.dependencies.images)
      }
    }

    // MARK: - Inline Playback Coordination

    func syncInlinePlaybackState(for input: TimelineCollectionInput) {
      inlinePlaybackCoordinator.pool = input.environment.readingServices.inlinePlaybackPool
      let visible = input.isPageVisible && collectionView.superview === view
      let playbackSuspended =
        !input.environment.inlinePlaybackEnabled || input.environment.scenePhase != .active
      inlinePlaybackCoordinator.setPageVisibility(
        visible: visible, playbackSuspended: playbackSuspended)
    }
  }
#endif
