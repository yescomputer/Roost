#if canImport(UIKit)
  import Foundation
  import RoostAppleBridges
  import RoostDomain
  import RoostIdentity
  import RoostMedia
  import SwiftUI
  import UIKit

  extension TimelineCollectionViewController {
    /// Current native post cell capability gate: `.full` enables text, media, quote, and link cards.
    static let activeNativeCapabilities: TimelineNativeRowCapabilities = .full

    func cellKind(for itemID: TimelineListItemID, input: TimelineCollectionInput)
      -> TimelineCellKind
    {
      guard case .row(let payload) = input.contents[itemID] else { return .hosted }
      let isAccessibility = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
      let feedback = input.environment.postActions.timelineFeedback
      let hasActiveFeedbackControls: Bool = {
        guard let feedback, feedback.available,
          let child = payload.row.renderingChildren.first,
          let (position, _) = input.model.feedbackContext(
            entry: payload.row.id, child: child.occurrence?.childID),
          let state = feedback.state(at: position)
        else { return false }
        return state.current != nil || state.result != nil || state.restored == false
      }()
      return TimelineNativeRowEligibility.classify(
        row: payload.row,
        query: input.query,
        section: payload.section,
        mediaGrid: payload.mediaGrid,
        showsWindowGaps: payload.showsWindowGaps,
        revealedPosts: payload.revealedPosts,
        isAccessibilitySize: isAccessibility,
        editHistoryAvailable: input.environment.postActions.editHistoryAvailable,
        hasActiveFeedbackControls: hasActiveFeedbackControls,
        capabilities: Self.activeNativeCapabilities
      ).kind
    }

    func configureNativePostCell(_ cell: TimelineNativePostCell, itemID: TimelineListItemID) {
      guard let input = currentInput,
        case .row(let payload) = appliedContents[itemID]
      else { return }
      recordCellConfiguration()
      if let previousItemID = cell.boundItemID, previousItemID != itemID {
        inlinePlaybackCoordinator.endDisplay(for: previousItemID)
      }
      let containerWidth = collectionView.bounds.width
      let cellEnv = input.environment.withCellContext(
        containerWidth: containerWidth,
        inlinePlaybackCoordinator: inlinePlaybackCoordinator,
        galleryZoomRegistry: galleryZoomRegistry,
        actionButtonPool: actionButtonPool,
        itemID: itemID)
      cell.configure(
        itemID: itemID,
        payload: payload,
        dependencies: input.dependencies,
        environment: cellEnv,
        controller: self)
    }

    func makeHostedFeedbackRestoreObserver(
      content: TimelineListItemContent,
      itemID: TimelineListItemID,
      input: TimelineCollectionInput
    ) -> (() -> Void)? {
      guard case .row(let payload) = content,
        let feedback = input.environment.postActions.timelineFeedback,
        feedback.available,
        let child = payload.row.renderingChildren.first,
        let (position, _) = input.model.feedbackContext(
          entry: payload.row.id, child: child.occurrence?.childID),
        let state = feedback.state(at: position),
        state.current != nil || state.result != nil || state.restored == false
      else { return nil }
      return { [weak self, weak feedback] in
        guard let self, let feedback else { return }
        let current = feedback.state(at: position)
        let active = current?.current != nil || current?.result != nil || current?.restored == false
        if !active {
          self.reconcileCellKindIfNeeded(for: itemID)
        }
      }
    }

    /// Switches a single item cleanly between `.nativePost` and `.hosted` via `reloadItems`
    /// without losing scroll position when runtime state (such as submitting/undoing For You
    /// feedback or toggling accessibility text sizes) changes its eligibility.
    func reconcileCellKindIfNeeded(for itemID: TimelineListItemID) {
      guard isViewLoaded, let input = currentInput else { return }
      let nextKind = cellKind(for: itemID, input: input)
      guard appliedCellKinds[itemID] != nextKind else { return }
      appliedCellKinds[itemID] = nextKind
      var snapshot = dataSource.snapshot()
      guard snapshot.indexOfItem(itemID) != nil else { return }
      let preAnchor = captureCurrentVisualAnchor() ?? lastStableVisualAnchor
      layout.invalidateItemHeight(itemID)
      snapshot.reloadItems([itemID])
      dataSource.apply(snapshot, animatingDifferences: false)
      layout.invalidateLayout()
      if !restoreStateMachine.isUserInteracting, let anchor = preAnchor,
        appliedItems.contains(anchor.itemID)
      {
        performSynchronousAnchorPreservation(anchor: anchor, useFraction: false)
      } else {
        collectionView.layoutIfNeeded()
      }
      updateVisibleCellsAndEntries()
    }

    /// Re-evaluates cell kinds across all applied items (for example after a Dynamic Type trait
    /// change flips between standard and accessibility text sizes), reloading only flipped items.
    func reconcileAllCellKindsForTraitChange() -> [TimelineListItemID] {
      guard let input = currentInput else { return [] }
      var flipped: [TimelineListItemID] = []
      for itemID in appliedItems {
        let nextKind = cellKind(for: itemID, input: input)
        if appliedCellKinds[itemID] != nextKind {
          appliedCellKinds[itemID] = nextKind
          flipped.append(itemID)
        }
      }
      return flipped
    }

    func invalidateNativeCellHeight(for itemID: TimelineListItemID) {
      guard isViewLoaded else { return }
      layout.invalidateItemHeight(itemID)
      layout.invalidateLayout()
      collectionView.layoutIfNeeded()
      updateVisibleCellsAndEntries()
    }

    func isVisibleCellStale(_ cell: UICollectionViewCell) -> Bool {
      if let hosted = cell as? TimelineHostedCollectionCell {
        return hosted.configuredEnvironmentGeneration != environmentGeneration
      }
      if let native = cell as? TimelineNativePostCell {
        return native.configuredEnvironmentGeneration != environmentGeneration
      }
      return false
    }

    func handleWillDisplayCell(_ cell: UICollectionViewCell, at indexPath: IndexPath) {
      let pageVisible = currentInput?.isPageVisible == true
      let exposureEnabled =
        pageVisible && currentInput?.environment.timelineOverlayPresented != true
      if let hosted = cell as? TimelineHostedCollectionCell {
        if hosted.configuredEnvironmentGeneration != environmentGeneration,
          let itemID = dataSource.itemIdentifier(for: indexPath)
        {
          configureHostedCell(hosted, itemID: itemID)
        }
        guard pageVisible else {
          hosted.hostedVisibility?.endDisplay()
          if let itemID = hosted.hostedItemID {
            inlinePlaybackCoordinator.endDisplay(for: itemID)
          }
          return
        }
        hosted.hostedVisibility?.update(displayed: true, fraction: visibleFraction(for: cell.frame))
        inlinePlaybackCoordinator.requestDeferredEvaluation()
      } else if let native = cell as? TimelineNativePostCell {
        if native.configuredEnvironmentGeneration != environmentGeneration,
          let itemID = dataSource.itemIdentifier(for: indexPath)
        {
          configureNativePostCell(native, itemID: itemID)
        }
        guard pageVisible else {
          native.endDisplay()
          if let itemID = native.boundItemID {
            inlinePlaybackCoordinator.endDisplay(for: itemID)
          }
          return
        }
        native.updateDisplayVisibility(
          displayed: true, fraction: visibleFraction(for: cell.frame),
          exposureEnabled: exposureEnabled)
        inlinePlaybackCoordinator.requestDeferredEvaluation()
      }
    }

    func handleDidEndDisplayingCell(_ cell: UICollectionViewCell) {
      if let hosted = cell as? TimelineHostedCollectionCell {
        hosted.hostedVisibility?.endDisplay()
        if let itemID = hosted.hostedItemID {
          inlinePlaybackCoordinator.endDisplay(for: itemID)
        }
      } else if let native = cell as? TimelineNativePostCell {
        native.endDisplay()
        if let itemID = native.boundItemID {
          inlinePlaybackCoordinator.endDisplay(for: itemID)
        }
      }
    }

    func endDisplayForCell(_ cell: UICollectionViewCell) {
      if let hosted = cell as? TimelineHostedCollectionCell {
        hosted.hostedVisibility?.endDisplay()
      } else if let native = cell as? TimelineNativePostCell {
        native.endDisplay()
      }
    }

    func updateCellVisibility(_ cell: UICollectionViewCell?, fraction: CGFloat) {
      if let hosted = cell as? TimelineHostedCollectionCell {
        hosted.hostedVisibility?.update(displayed: true, fraction: fraction)
      } else if let native = cell as? TimelineNativePostCell {
        let exposureEnabled =
          currentInput?.isPageVisible == true
          && currentInput?.environment.timelineOverlayPresented != true
        native.updateDisplayVisibility(
          displayed: true, fraction: fraction, exposureEnabled: exposureEnabled)
      }
    }

    func applyVisibleTraitChangeSnapshot() {
      var snapshot = dataSource.snapshot()
      let flipped = reconcileAllCellKindsForTraitChange().filter { snapshot.indexOfItem($0) != nil }
      let flippedSet = Set(flipped)
      let visibleIDs = collectionView.indexPathsForVisibleItems.compactMap {
        dataSource.itemIdentifier(for: $0)
      }
      let existingVisible = visibleIDs.filter {
        snapshot.indexOfItem($0) != nil && !flippedSet.contains($0)
      }
      if !flipped.isEmpty {
        snapshot.reloadItems(flipped)
      }
      if !existingVisible.isEmpty {
        snapshot.reconfigureItems(existingVisible)
      }
      if !flipped.isEmpty || !existingVisible.isEmpty {
        dataSource.apply(snapshot, animatingDifferences: false)
        for cell in collectionView.visibleCells {
          (cell as? TimelineHostedCollectionCell)?.invalidateIntrinsicContentSize()
        }
      }
    }

    // MARK: - Native Cell Modal Presentations

    func presentShareSheet(url: URL, sourceView: UIView) {
      let activity = UIActivityViewController(activityItems: [url], applicationActivities: nil)
      if let popover = activity.popoverPresentationController {
        popover.sourceView = sourceView
        popover.sourceRect = sourceView.bounds
      }
      topmostPresenter().present(activity, animated: true)
    }

    func presentDeleteConfirmation(for post: PostRowModel, deletePost: DeletePostAction) {
      let alert = UIAlertController(
        title: String(localized: "Delete this post?"),
        message: String(localized: "It is removed from X. This can't be undone."),
        preferredStyle: .alert)
      alert.addAction(
        UIAlertAction(title: String(localized: "Delete"), style: .destructive) { _ in
          Task { _ = await deletePost.perform(post) }
        })
      alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
      topmostPresenter().present(alert, animated: true)
    }

    func presentPostAnalytics(
      post: PostIdentity,
      createdAt: Date?,
      owner: AccountRef,
      source: any PostAnalyticsReading,
      environment: TimelineHostedEnvironment
    ) {
      let view = PostAnalyticsView(
        post: post, createdAt: createdAt, owner: owner, source: source
      )
      .environment(\.postActions, environment.postActions)
      .environment(\.readingDisplay, environment.readingDisplay)
      presentLightSheet(UIHostingController(rootView: view))
    }

    func presentMediaSaveResults(
      _ presentation: MediaSavePresentation,
      saver: MediaSaver,
      images: any ImageLoading,
      environment: MediaEnvironment
    ) {
      let view = MediaSaveResultsView(
        presentation: presentation, saver: saver, images: images, environment: environment)
      presentLightSheet(UIHostingController(rootView: view))
    }

    /// A sheet of a few rows opens at half height and can be pulled to full, as the SwiftUI
    /// sheets' `presentationDetents([.medium, .large])` do.
    private func presentLightSheet(_ host: UIViewController) {
      host.sheetPresentationController?.detents = [.medium(), .large()]
      topmostPresenter().present(host, animated: true)
    }

    func presentMediaDescription(
      description: String,
      isImage: Bool,
      environment: TimelineHostedEnvironment
    ) {
      let presenter = topmostPresenter()
      var hostRef: UIHostingController<AnyView>?
      let sheet = MediaDescriptionSheetView(description: description, isImage: isImage) {
        hostRef?.dismiss(animated: true)
      }
      .environment(\.readingDisplay, environment.readingDisplay)
      .tint(environment.tint)
      let host = UIHostingController(rootView: AnyView(sheet))
      hostRef = host
      presenter.present(host, animated: true)
    }

    private func topmostPresenter() -> UIViewController {
      var presenter: UIViewController = self
      while let presented = presenter.presentedViewController, !presented.isBeingDismissed {
        presenter = presented
      }
      return presenter
    }
  }
#endif
