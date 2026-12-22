#if canImport(UIKit)
  import CoreGraphics
  import Foundation
  import RoostDomain
  import RoostIdentity
  import SwiftUI
  import UIKit

  extension TimelineCollectionViewController {
    // MARK: - Sticky Section Controls Supplementary View, Entity Header Title & Sort Transitions

    func configureSupplementaryRegistration() {
      supplementaryRegistration = UICollectionView.SupplementaryRegistration<
        TimelineHostedSupplementaryView
      >(elementKind: TimelineCollectionLayout.sectionControlsElementKind) {
        [weak self] view, _, _ in
        self?.configureStickySectionControlsView(view)
      }

      dataSource.supplementaryViewProvider = { [weak self] collectionView, kind, indexPath in
        guard let self, kind == TimelineCollectionLayout.sectionControlsElementKind else {
          return nil
        }
        return collectionView.dequeueConfiguredReusableSupplementary(
          using: self.supplementaryRegistration, for: indexPath)
      }
    }

    func configureStickySectionControlsView(_ view: TimelineHostedSupplementaryView) {
      guard let input = currentInput, let content = input.sectionControlsContent else { return }
      let containerWidth = collectionView.bounds.width
      let cellEnvironment = input.environment.withCellContext(
        containerWidth: containerWidth, visibility: TimelineHostedCellVisibility())
      let config = UIHostingConfiguration {
        TimelineStickySectionControlsRootView(
          content: content,
          environment: cellEnvironment
        )
      }
      .margins(.all, 0)
      view.apply(configuration: config)
      view.configuredEnvironmentGeneration = environmentGeneration
      view.configuredToken = input.sectionControlsToken
      view.setPinned(
        layout.isStickyPinned(), page: stickyPageColor(input))
    }

    func syncLiveStickySectionControlsViewIfNeeded(
      input: TimelineCollectionInput, envChanged: Bool, layoutInvalidated: Bool
    ) {
      let hasSticky = input.sectionControlsContent != nil
      let tokenChanged =
        input.sectionControlsToken == nil
        || input.sectionControlsToken != appliedSectionControlsToken
      let availabilityChanged = hasSticky != appliedHasStickySectionControls
      appliedSectionControlsToken = input.sectionControlsToken
      appliedHasStickySectionControls = hasSticky

      guard hasSticky else {
        if input.surface.sectionControlsPinned { input.surface.sectionControlsPinned = false }
        return
      }

      guard isViewLoaded, collectionView.numberOfSections > 0 else { return }
      guard
        let view = collectionView.supplementaryView(
          forElementKind: TimelineCollectionLayout.sectionControlsElementKind,
          at: TimelineCollectionLayout.sectionControlsIndexPath)
          as? TimelineHostedSupplementaryView
      else {
        if tokenChanged || layoutInvalidated {
          layout.invalidateStickyMeasuredHeight()
        }
        return
      }

      if availabilityChanged || tokenChanged || envChanged || layoutInvalidated
        || view.configuredEnvironmentGeneration != environmentGeneration
      {
        configureStickySectionControlsView(view)
        if collectionView.bounds.width > 0,
          let measured = view.measureHeight(forWidth: collectionView.bounds.width),
          abs(measured - layout.engine.stickyHeight) > 0.5
        {
          layout.applyMeasuredStickyHeight(measured)
          reconfigureEmptyStateIfViewportHeightChanged()
        }
      }
    }

    /// Measures the section controls before the first rows are positioned. Restoring a row
    /// against the estimated height left the page scrolled by the difference once the real height
    /// arrived, so a page left at its top opened with its controls pinned and its first row cut.
    func measureStickySectionControlsIfNeeded() {
      let width = collectionView.bounds.width
      guard layout.hasStickySectionControls, layout.stickyMeasuredHeight == nil, width > 0 else {
        return
      }
      let sizing = TimelineHostedSupplementaryView(
        frame: CGRect(x: 0, y: 0, width: width, height: layout.plannedStickyHeight))
      configureStickySectionControlsView(sizing)
      if let height = sizing.measureHeight(forWidth: width) {
        layout.seedStickyHeight(height)
      }
    }

    func syncStickyPositionForTopInsetChangeIfNeeded() {
      guard isViewLoaded, layout.hasStickySectionControls, collectionView.numberOfSections > 0
      else { return }
      if abs(collectionView.adjustedContentInset.top - layout.lastAppliedStickyTopInset) > 0.001 {
        layout.invalidateStickySupplementaryPosition()
      }
      syncStickyPinnedSurfaceState()
    }

    func syncStickyPinnedSurfaceState() {
      guard let input = currentInput else { return }
      let pinned = layout.isStickyPinned()
      if input.surface.sectionControlsPinned != pinned {
        input.surface.sectionControlsPinned = pinned
      }
      if isViewLoaded, collectionView.numberOfSections > 0,
        let supplementary = collectionView.supplementaryView(
          forElementKind: TimelineCollectionLayout.sectionControlsElementKind,
          at: TimelineCollectionLayout.sectionControlsIndexPath)
          as? TimelineHostedSupplementaryView
      {
        supplementary.setPinned(pinned, page: stickyPageColor(input))
      }
    }

    /// The page color pinned section controls stand on: the reader's theme page (Dim, Paper),
    /// else the system background.
    private func stickyPageColor(_ input: TimelineCollectionInput) -> UIColor? {
      input.environment.readingDisplay.pageBackground.map { UIColor($0) }
    }

    func updateEntityHeaderVisibilityIfNeeded(normalizedOffset: CGFloat) {
      guard let input = currentInput else { return }
      let headerFrame: CGRect? = {
        guard input.namesEntity, let headerID = input.entityHeaderItemID else { return nil }
        return layout.frame(for: headerID)
      }()
      let scrolledOut = TimelineEntityHeaderTitlePolicy.isHeaderScrolledOut(
        namesEntity: input.namesEntity,
        headerFrame: headerFrame,
        visibleTop: normalizedOffset)
      if input.surface.headerScrolledOut != scrolledOut {
        input.surface.headerScrolledOut = scrolledOut
      }
    }

    func resolveProfileSortPositioningAction(
      transition: TimelineSortAnchorState.Transition,
      input: TimelineCollectionInput,
      newItems: [TimelineListItemID]
    ) -> PositioningAction? {
      switch transition {
      case .none:
        return nil

      case .enteredPopular(let wasPinned):
        if wasPinned, layout.hasStickySectionControls, layout.engine.stickyNaturalY > 0.5 {
          return .scrollToNormalizedOffset(layout.engine.stickyNaturalY, animated: false)
        }
        return .scrollToTop(animated: false)

      case .returnedToLatest(let savedAnchor, let wasAtTop, let useFraction):
        if wasAtTop {
          return .scrollToTop(animated: false)
        }
        if let savedAnchor, newItems.contains(savedAnchor.itemID) {
          return .farRestore(anchor: savedAnchor, useFraction: useFraction)
        }
        if let savedAnchor,
          let renderID = savedAnchor.itemID.renderingIdentity,
          let entry = input.model.entryIdentity(for: renderID),
          let projected = input.model.projectedAnchor(
            ViewportAnchor(entryID: entry.entryID, offset: Double(savedAnchor.intraRowOffset))),
          let fallback = resolveVisualAnchor(for: projected, input: input)
        {
          return .farRestore(anchor: fallback, useFraction: false)
        }
        return .scrollToTop(animated: false)
      }
    }
  }
#endif
