#if canImport(UIKit)
  import CoreGraphics
  import Foundation
  import RoostApplication
  import RoostDomain
  import RoostIdentity
  import UIKit

  extension TimelineCollectionViewController {
    // MARK: - Positioning & Anchor Resolution

    enum PositioningAction {
      case none
      case scrollToTop(animated: Bool)
      case scrollToItem(
        TimelineListItemID, alignment: TimelineListScrollRequest.Alignment, animated: Bool)
      case scrollToNormalizedOffset(CGFloat, animated: Bool)
      case preserveAnchor(anchor: TimelineVisualAnchor, useFraction: Bool)
      case farRestore(anchor: TimelineVisualAnchor, useFraction: Bool, overrideUser: Bool = false)
    }

    func explicitFocalOffset(from action: PositioningAction) -> CGFloat? {
      switch action {
      case .preserveAnchor(let anchor, _), .farRestore(let anchor, _, _):
        return focalEquivalentOffset(for: anchor)
      default:
        return nil
      }
    }

    /// The visible place in the focused post, when `next` is the same post's page in another
    /// reply order.
    func captureReplyOrderAnchor(
      from previous: TimelineCollectionInput, to next: TimelineCollectionInput
    ) -> TimelineVisualAnchor? {
      // Opening the new order's page renews its rendering once more before its rows arrive.
      if previous.query == next.query, previous.account == next.account { return replyOrderAnchor }
      guard previous.isDetailPage, next.isDetailPage, previous.account == next.account,
        previous.query.sort != next.query.sort, previous.query.owner == next.query.owner,
        previous.query.child == next.query.child, let anchor = captureCurrentVisualAnchor(),
        let item = anchor.itemID.underReplyOrder(
          from: previous.query, to: next.query, account: next.account)
      else { return nil }
      return TimelineVisualAnchor(
        itemID: item, intraRowOffset: anchor.intraRowOffset,
        intraRowFraction: anchor.intraRowFraction)
    }

    func resolvePositioningAction(
      input: TimelineCollectionInput,
      pageIdentityChanged: Bool,
      structureChanged: Bool,
      layoutKeyInvalidated: Bool,
      localSearchTransition: TimelineLocalSearchAnchorState.Transition,
      sortTransition: TimelineSortAnchorState.Transition,
      oldItems: [TimelineListItemID],
      newItems: [TimelineListItemID],
      preApplyAnchor: TimelineVisualAnchor?
    ) -> PositioningAction {
      // 1. Explicit one-shot sequenced scroll request (keyboard j/k, gallery return, outline jump, top).
      if let request = input.scrollRequest,
        restoreStateMachine.consumeRequestIfNew(request.sequence)
      {
        switch request.kind {
        case .top(let animated):
          return .scrollToTop(animated: animated)
        case .item(let id, let alignment, let animated):
          return .scrollToItem(id, alignment: alignment, animated: animated)
        case .normalizedOffset(let y, let animated):
          return .scrollToNormalizedOffset(y, animated: animated)
        case .anchor(let anchor):
          if let target = resolveVisualAnchor(for: anchor, input: input) {
            return .farRestore(anchor: target, useFraction: false, overrideUser: true)
          }
          return .none
        }
      }

      // 1a. If an animated scroll-to-top (e.g. Home tab topAndRefresh) is in flight when a
      // snapshot update arrives, finish cleanly at top so UIKit cannot swallow the end callback
      // or pull the list back down via anchor preservation.
      if pendingAnimatedScrollToTop, !restoreStateMachine.isUserInteracting {
        if let rev = input.pageState?.revision {
          lastHandledEffectRevision = rev
        }
        return .scrollToTop(animated: false)
      }

      // 1b. Local search snapshot transitions (Bookmarks / Community loaded search in same controller).
      if let localAction = resolveLocalSearchPositioningAction(
        transition: localSearchTransition, input: input, newItems: newItems)
      {
        return localAction
      }
      if input.isLocalSearch {
        if layoutKeyInvalidated, !restoreStateMachine.isUserInteracting,
          let anchor = preApplyAnchor, newItems.contains(anchor.itemID)
        {
          return .preserveAnchor(anchor: anchor, useFraction: true)
        }
        return .none
      }

      // 1c. Profile posts sort switch (.latest <-> .popular) inside the same controller.
      if let sortAction = resolveProfileSortPositioningAction(
        transition: sortTransition, input: input, newItems: newItems)
      {
        return sortAction
      }

      // 1d. Another reply order chosen on this post: stay where the order was changed.
      if let carried = replyOrderAnchor {
        if hasUserInteracted || restoreStateMachine.isUserInteracting {
          replyOrderAnchor = nil
        } else if newItems.contains(carried.itemID) {
          if !input.rows.isEmpty {
            replyOrderAnchor = nil
            hasRestoredInitialAnchor = true
            hasRestoredSavedArticleAnchor = true
            if let rev = input.pageState?.revision { lastHandledEffectRevision = rev }
          }
          return .farRestore(anchor: carried, useFraction: false)
        }
      }

      // 2. Saved mid-article paragraph anchor (e.g. detail page recreated after embedded post return).
      if input.isDetailPage, !hasRestoredSavedArticleAnchor, !hasUserInteracted,
        !restoreStateMachine.isUserInteracting,
        let savedParagraph = input.articlePositions?.anchor(for: input.account, query: input.query)
      {
        let focalRow = TimelineRowRenderingIdentity.focal(input.query, input.account)
        let visual = savedParagraph.visualAnchor(for: focalRow)
        if newItems.contains(visual.itemID) {
          hasRestoredSavedArticleAnchor = true
          hasRestoredInitialAnchor = true
          if let rev = input.pageState?.revision {
            lastHandledEffectRevision = rev
          }
          return .farRestore(anchor: visual, useFraction: true)
        }
      }

      // 3. First display of loaded rows: restore saved viewport anchor before first on-screen frame.
      if !hasRestoredInitialAnchor, !input.rows.isEmpty,
        input.cacheState == .fresh || input.cacheState == .stale
      {
        hasRestoredInitialAnchor = true
        if let rev = input.pageState?.revision {
          lastHandledEffectRevision = rev
        }
        // A page whose opening read lands at the latest rows starts there: restoring a row
        // further down first and then jumping to the top reads as a scroll, and a search's
        // navigation bar folds its field away for good on it.
        let startsAtTop =
          input.model.refreshShowsLatest
          || (!hasOpened && TimelineInitialRestorePolicy.opensAtTop(input.query))
        hasOpened = true
        let savedViewport =
          (startsAtTop ? nil : input.pageState?.viewport)
          ?? input.initialFallbackAnchor
        let projected = savedViewport.flatMap { input.model.projectedAnchor($0) }
        let target = projected.flatMap { resolveVisualAnchor(for: $0, input: input) }
        switch TimelineInitialRestorePolicy.resolve(
          projected: projected,
          firstRowEntryID: input.rows.first?.id.entryID,
          target: target,
          preApplyAnchor: preApplyAnchor,
          newItems: newItems)
        {
        case .stayAtTop:
          return .scrollToTop(animated: false)
        case .preserve(let anchor):
          return .preserveAnchor(anchor: anchor, useFraction: false)
        case .farRestore(let anchor):
          return .farRestore(anchor: anchor, useFraction: false)
        case .none:
          break
        }
      }

      // 4. Authoritative domain effect (.preserve / .fallback) on new TimelineState revision.
      if !input.model.isViewportRetained,
        let state = input.pageState,
        state.revision != lastHandledEffectRevision
      {
        lastHandledEffectRevision = state.revision
        // Only reveal a short new prefix to someone still at the very top.
        if input.model.feedUpdates.revealRevision == state.revision,
          isAtTopForReselection, !restoreStateMachine.isUserInteracting
        {
          return .scrollToTop(animated: false)
        }
        switch state.effect {
        case .preserve(let domainAnchor):
          if let target = resolveVisualAnchor(for: domainAnchor, input: input) {
            if let pre = preApplyAnchor,
              newItems.contains(pre.itemID),
              oldItems.contains(pre.itemID)
            {
              if pre.itemID.renderingIdentity == target.itemID.renderingIdentity {
                if !pre.itemID.isRowHeader
                  || (abs(target.intraRowOffset) <= 0.5 && pre.intraRowOffset > 0.5)
                  || !input.isDetailPage
                {
                  return .preserveAnchor(anchor: pre, useFraction: false)
                }
              } else if hasUserInteracted {
                return .preserveAnchor(anchor: pre, useFraction: false)
              }
            }
            return .preserveAnchor(anchor: target, useFraction: false)
          }
        case .fallback(let maybeAnchor):
          if let fallback = maybeAnchor,
            let target = resolveVisualAnchor(for: fallback, input: input)
          {
            // The row stands in for one that went away, with no offset of its own: it shows
            // below the section controls, not under them, and the first row means the top.
            switch TimelineStickySectionPolicy.placement(
              of: target,
              stickyHeight: layout.hasStickySectionControls
                ? layout.plannedStickyHeight : 0,
              isFirstRow: newItems.first { !$0.isDecorativeOnly } == target.itemID)
            {
            case .top: return .scrollToTop(animated: false)
            case .anchor(let anchor): return .farRestore(anchor: anchor, useFraction: false)
            }
          }
          return .scrollToTop(animated: false)
        case .none:
          break
        }
      }

      // 5. Layout invalidation (rotation, typography, line height, density, Dynamic Type) preserves
      // reading row/paragraph at its relative fractional position.
      if layoutKeyInvalidated, !restoreStateMachine.isUserInteracting,
        let anchor = preApplyAnchor, newItems.contains(anchor.itemID)
      {
        return .preserveAnchor(anchor: anchor, useFraction: true)
      }

      // 6. Structural insertion/removal above current anchor preserves anchor even without domain effect.
      if structureChanged, !pageIdentityChanged, !restoreStateMachine.isUserInteracting,
        let anchor = preApplyAnchor,
        let oldIndex = oldItems.firstIndex(of: anchor.itemID),
        let newIndex = newItems.firstIndex(of: anchor.itemID),
        oldIndex != newIndex
      {
        return .preserveAnchor(anchor: anchor, useFraction: false)
      }

      if pageIdentityChanged {
        return .scrollToTop(animated: false)
      }
      return .none
    }

    func executePositioningAction(
      _ action: PositioningAction, input: TimelineCollectionInput
    ) {
      switch action {
      case .none:
        collectionView.layoutIfNeeded()

      case .scrollToTop(let animated):
        performScrollToTop(animated: animated)

      case .scrollToItem(let itemID, let alignment, let animated):
        restoreStateMachine.cancelActive()
        pendingAnimatedJumpTarget = nil
        pendingFractionalSelfSizeAnchor = nil
        collectionView.layoutIfNeeded()
        guard let indexPath = dataSource.indexPath(for: itemID) else { return }
        let position: UICollectionView.ScrollPosition =
          alignment == .center ? .centeredVertically : .top
        collectionView.scrollToItem(at: indexPath, at: position, animated: animated)
        if !animated { collectionView.layoutIfNeeded() }

      case .scrollToNormalizedOffset(let normalizedY, let animated):
        restoreStateMachine.cancelActive()
        pendingAnimatedJumpTarget = nil
        pendingFractionalSelfSizeAnchor = nil
        collectionView.layoutIfNeeded()
        let targetY = clampedContentOffsetY(forVisibleTop: normalizedY)
        collectionView.setContentOffset(CGPoint(x: 0, y: targetY), animated: animated)
        if !animated { collectionView.layoutIfNeeded() }

      case .preserveAnchor(let anchor, let useFraction):
        performSynchronousAnchorPreservation(anchor: anchor, useFraction: useFraction)

      case .farRestore(let anchor, let useFraction, let overrideUser):
        performSynchronousFarRestore(
          anchor: anchor, useFraction: useFraction, overrideUser: overrideUser)
      }
    }
  }
#endif
