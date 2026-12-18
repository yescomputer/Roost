#if canImport(UIKit)
  import Foundation
  import RoostDomain
  import RoostIdentity
  import RoostMedia
  import SwiftUI
  import UIKit

  extension TimelineCollectionViewController {
    /// Holds the active UIKit-presented gallery session for this reading list controller.
    @MainActor
    final class PresentedGallerySession {
      let itemID: UUID
      weak var controller: GalleryHostingController?
      let environmentBox: GalleryHostedEnvironmentBox
      var isDismissing = false

      init(
        itemID: UUID,
        controller: GalleryHostingController,
        environmentBox: GalleryHostedEnvironmentBox
      ) {
        self.itemID = itemID
        self.controller = controller
        self.environmentBox = environmentBox
      }
    }

    var presentedGalleryController: GalleryHostingController? {
      presentedGallery?.controller
    }

    func syncGalleryPresentation() {
      guard isViewLoaded else { return }
      guard let input = currentInput else {
        pendingGalleryPresentationID = nil
        dismissPresentedGallery(animated: false)
        return
      }

      guard let desired = input.galleryItem else {
        pendingGalleryPresentationID = nil
        dismissedGalleryID = nil
        dismissPresentedGallery(animated: false)
        return
      }

      if desired.id == dismissedGalleryID {
        pendingGalleryPresentationID = nil
        return
      }
      dismissedGalleryID = nil

      if let session = presentedGallery {
        if session.itemID == desired.id {
          if session.isDismissing {
            return
          }
          if let controller = session.controller,
            controller.presentingViewController != nil || controller.isBeingPresented
          {
            session.environmentBox.update(environment: input.environment, locale: input.locale)
            return
          }
          // Controller was already dismissed externally.
          presentedGallery = nil
        } else {
          // Switching to a different gallery item: dismiss the previous one first.
          dismissPresentedGallery(animated: false)
        }
      }

      guard view.window != nil, !isBeingDismissed, !isBeingPresented else { return }

      if let coordinator = transitionCoordinator ?? navigationController?.transitionCoordinator
        ?? presentedViewController.flatMap({
          ($0.isBeingDismissed || $0.isBeingPresented) ? $0.transitionCoordinator : nil
        })
      {
        if !pendingGalleryAfterTransition {
          pendingGalleryAfterTransition = true
          coordinator.animate(alongsideTransition: nil) { [weak self] _ in
            guard let self else { return }
            self.pendingGalleryAfterTransition = false
            self.syncGalleryPresentation()
          }
        }
        return
      }

      guard galleryPresentationHost() != nil else {
        let transitioning =
          presentedViewController?.isBeingDismissed == true
          || presentedViewController?.isBeingPresented == true
        if !transitioning {
          rejectBlockedGalleryPresentation(id: desired.id)
        }
        return
      }
      guard pendingGalleryPresentationID != desired.id else { return }
      let desiredID = desired.id
      pendingGalleryPresentationID = desiredID
      // Defer UIKit presentation out of SwiftUI's `updateUIViewController` transaction so
      // `MediaGalleryView`'s inner `NavigationStack` mounts outside the presenting page's
      // active navigation graph update and creates its own `UINavigationController` / bar.
      DispatchQueue.main.async { [weak self] in
        MainActor.assumeIsolated {
          guard let self, self.pendingGalleryPresentationID == desiredID else { return }
          self.pendingGalleryPresentationID = nil
          guard let latestInput = self.currentInput,
            let latestDesired = latestInput.galleryItem,
            latestDesired.id == desiredID,
            self.dismissedGalleryID != desiredID,
            self.presentedGallery == nil,
            self.view.window != nil,
            !self.isBeingDismissed,
            !self.isBeingPresented
          else { return }
          guard let host = self.galleryPresentationHost() else {
            let transitioning =
              self.presentedViewController?.isBeingDismissed == true
              || self.presentedViewController?.isBeingPresented == true
            if transitioning {
              self.syncGalleryPresentation()
            } else {
              self.rejectBlockedGalleryPresentation(id: desiredID)
            }
            return
          }
          self.presentGalleryController(for: latestDesired, input: latestInput, on: host)
        }
      }
    }

    /// Returns the view controller that may host a full-screen gallery presentation.
    ///
    /// An active `UISearchController` (including SwiftUI's `SwiftUISearchController` when
    /// `.searchable` remains presented above search results) reports itself as
    /// `presentedViewController` on this controller without being an unrelated modal blocker;
    /// presenting from it opens the gallery immediately while preserving the search state.
    private func galleryPresentationHost() -> UIViewController? {
      guard let presented = presentedViewController else { return self }
      if let search = presented as? UISearchController,
        !search.isBeingDismissed,
        !search.isBeingPresented,
        search.presentedViewController == nil
      {
        return search
      }
      return nil
    }

    /// Clears a gallery request that cannot be presented because another modal already owns the
    /// presentation context, preventing `exposureIsActive` / inline playback from staying disabled
    /// and preventing the stale item from popping up once that modal dismisses.
    private func rejectBlockedGalleryPresentation(id: UUID) {
      dismissedGalleryID = id
      pendingGalleryPresentationID = nil
      DispatchQueue.main.async { [weak self] in
        MainActor.assumeIsolated {
          guard let self, self.dismissedGalleryID == id,
            self.presentedGallery?.itemID != id
          else { return }
          self.currentInput?.onGalleryDismissed(id)
        }
      }
    }

    private func presentGalleryController(
      for item: GalleryItem,
      input: TimelineCollectionInput,
      on host: UIViewController
    ) {
      let reduceMotion = unsafe UIAccessibility.isReduceMotionEnabled
      let origin = item.zoomOrigin
      let initialTarget = origin?.mediaIdentity(for: item.selectedID)
      let scopeMatchesOwner = origin?.matchesOwner(input.account) == true
      let scopeValid = origin?.isScopeValid == true
      let initialAnchor = initialTarget.flatMap {
        resolveAnchorForCurrentViewport(for: $0, syncCarousel: false, alignCarouselToLeading: false)
      }

      let style = GalleryTransitionPolicy.presentationStyle(
        originIdentity: initialTarget,
        scopeMatchesOwner: scopeMatchesOwner,
        scopeValid: scopeValid,
        reduceMotion: reduceMotion,
        anchorAvailable: initialAnchor != nil)

      let usesZoom: Bool
      if case .zoom = style {
        usesZoom = true
      } else {
        usesZoom = false
      }
      if item.initialCover == nil {
        item.initialCover = initialAnchor.flatMap(Self.displayedPicture(in:))
      }

      let environmentBox = GalleryHostedEnvironmentBox(
        environment: input.environment, locale: input.locale)
      let bridge = GalleryPresentationBridge()
      let galleryController = GalleryHostingController(
        item: item,
        images: input.dependencies.images,
        mediaEnvironment: input.dependencies.mediaEnvironment,
        environmentBox: environmentBox,
        bridge: bridge,
        usesZoomTransition: usesZoom)

      bridge.onSelectionChanged = { [weak self, weak item] selectedID in
        guard let self, let item else { return }
        self.synchronizeCarouselSelectionIfNeeded(for: item, selectedID: selectedID)
      }

      bridge.onRequestDismiss = { [weak self, weak galleryController] in
        guard let self, let galleryController else { return }
        self.requestDismissPresentedGallery(galleryController)
      }

      galleryController.onWillDismiss = { [weak self, weak galleryController] itemID, dismissing in
        guard let self, let galleryController,
          let session = self.presentedGallery, session.controller === galleryController
        else { return }
        session.isDismissing = dismissing
        if dismissing {
          self.dismissedGalleryID = itemID
        } else if self.dismissedGalleryID == itemID {
          self.dismissedGalleryID = nil
        }
      }

      galleryController.onDidDismiss = { [weak self, weak galleryController] dismissedID in
        guard let self else { return }
        self.dismissedGalleryID = dismissedID
        if let galleryController, self.presentedGallery?.controller === galleryController {
          self.presentedGallery = nil
        } else if galleryController == nil, self.presentedGallery?.itemID == dismissedID {
          self.presentedGallery = nil
        }
        self.currentInput?.onGalleryDismissed(dismissedID)
      }

      if usesZoom {
        let zoomOptions = UIViewController.Transition.ZoomOptions()
        // Over a video or GIF the gallery's own drag follows the finger (AVKit stops UIKit's
        // swipe there); UIKit's would otherwise start too from a touch beside the player.
        zoomOptions.interactiveDismissShouldBegin = { [weak galleryController] context in
          guard let galleryController, context.willBegin else { return false }
          return galleryController.allowsInteractiveDismissNow
            && !galleryController.followsOwnDragDismiss
        }

        galleryController.preferredTransition = .zoom(options: zoomOptions) {
          [weak self, weak galleryController, weak item] _ in
          guard let self, let item else { return nil }
          let isDismissPhase =
            galleryController?.isBeingDismissed == true
            || (galleryController?.presentingViewController != nil
              && galleryController?.isBeingPresented == false)
          return self.resolveGalleryZoomSourceView(for: item, isDismissing: isDismissPhase)
        }
      }

      presentedGallery = PresentedGallerySession(
        itemID: item.id, controller: galleryController, environmentBox: environmentBox)

      // Under Reduce Motion the black page dissolves in and out instead of cutting.
      if reduceMotion { galleryController.modalTransitionStyle = .crossDissolve }
      host.present(galleryController, animated: true)
      if galleryController.presentingViewController == nil && !galleryController.isBeingPresented {
        presentedGallery = nil
        rejectBlockedGalleryPresentation(id: item.id)
      }
    }

    /// The decoded picture a media tile shows: its image view's image, if one fills most of it.
    /// A hosted tile draws without image views and gives none.
    static func displayedPicture(in tile: UIView) -> UIImage? {
      var queue: [UIView] = [tile]
      while !queue.isEmpty {
        let view = queue.removeFirst()
        if let imageView = view as? UIImageView, let image = imageView.image, !imageView.isHidden,
          imageView.bounds.width * imageView.bounds.height
            >= tile.bounds.width * tile.bounds.height * 0.5
        {
          return image
        }
        queue.append(contentsOf: view.subviews)
      }
      return nil
    }

    private func requestDismissPresentedGallery(_ controller: GalleryHostingController) {
      guard let session = presentedGallery, session.controller === controller else { return }
      guard !session.isDismissing else { return }
      session.isDismissing = true
      dismissedGalleryID = controller.item.id
      synchronizeCarouselSelectionIfNeeded(
        for: controller.item, selectedID: controller.item.selectedID)
      // Under Reduce Motion the presentation's cross dissolve plays back; a page a drag
      // already carried off the screen just ends.
      if controller.presentingViewController != nil {
        controller.dismiss(animated: !controller.dismissesWithoutAnimation) { [weak controller] in
          controller?.finalizeDismissalIfNeeded()
        }
      } else {
        controller.finalizeDismissalIfNeeded()
      }
    }

    func dismissPresentedGallery(animated: Bool) {
      guard let session = presentedGallery else { return }
      dismissedGalleryID = session.itemID
      presentedGallery = nil
      guard let controller = session.controller else { return }
      session.isDismissing = true
      controller.onDidDismiss = nil
      if controller.presentingViewController != nil {
        controller.dismiss(animated: animated) { [weak controller] in
          controller?.finalizeDismissalIfNeeded()
        }
      } else {
        controller.finalizeDismissalIfNeeded()
      }
    }

    func synchronizeCarouselSelectionIfNeeded(for item: GalleryItem, selectedID: MediaIdentity) {
      guard let input = currentInput,
        let origin = item.zoomOrigin,
        let rowStateKey = origin.rowStateKey,
        let rowState = input.environment.postContext.rowState,
        let target = GalleryTransitionPolicy.carouselSyncTarget(
          selectedMediaID: selectedID,
          carouselMediaIDs: origin.carouselMediaIDs,
          scopeMatchesOwner: origin.matchesOwner(input.account),
          scopeValid: origin.isScopeValid)
      else { return }
      rowState.setSelectedMedia(target, for: rowStateKey)
    }

    func resolveGalleryZoomSourceView(
      for item: GalleryItem,
      isDismissing: Bool
    ) -> UIView? {
      guard isViewLoaded, collectionView.superview === view, !view.isHidden,
        let input = currentInput
      else {
        if isDismissing { lastResolvedDismissZoom = .fallback }
        return nil
      }

      let reduceMotion = unsafe UIAccessibility.isReduceMotionEnabled
      let origin = item.zoomOrigin
      let selectedID = item.selectedID
      let target = origin?.mediaIdentity(for: selectedID)
      let scopeMatchesOwner = origin?.matchesOwner(input.account) == true
      let scopeValid = origin?.isScopeValid == true

      if isDismissing {
        synchronizeCarouselSelectionIfNeeded(for: item, selectedID: selectedID)
      }

      let anchor: UIView?
      if let target, !reduceMotion, scopeMatchesOwner, scopeValid {
        anchor = resolveAnchorForCurrentViewport(
          for: target,
          syncCarousel: isDismissing,
          alignCarouselToLeading: isDismissing && selectedID != item.initialID)
      } else {
        anchor = nil
      }

      let resolution = GalleryTransitionPolicy.dismissSource(
        currentTarget: target,
        scopeMatchesOwner: scopeMatchesOwner,
        scopeValid: scopeValid,
        reduceMotion: reduceMotion,
        anchorVisibleOnScreen: anchor != nil)

      if isDismissing {
        lastResolvedDismissZoom = resolution
      }

      switch resolution {
      case .zoomTo:
        return anchor
      case .fallback:
        return nil
      }
    }

    private func resolveAnchorForCurrentViewport(
      for identity: ReadingZoomIdentity,
      syncCarousel: Bool,
      alignCarouselToLeading: Bool
    ) -> UIView? {
      guard isViewLoaded, collectionView.superview === view, !view.isHidden else { return nil }
      return galleryZoomRegistry.resolveVisibleAnchor(
        for: identity,
        in: collectionView,
        visibleRect: visibleContentRect(),
        validItems: Set(appliedItems),
        syncCarousel: syncCarousel,
        alignCarouselToLeading: alignCarouselToLeading)
    }
  }
#endif
