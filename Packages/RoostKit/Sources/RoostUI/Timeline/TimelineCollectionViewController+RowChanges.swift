#if canImport(UIKit)
  import SwiftUI
  import UIKit

  extension TimelineRowStateKey.Item {
    var renderingIdentity: TimelineRowRenderingIdentity {
      switch self {
      case .entry(let entry, child: _): .entry(entry)
      case .focal(let query, let account): .focal(query, account)
      }
    }
  }

  extension TimelineCollectionViewController {
    /// The reader's own tap changed this row (expanding its text, revealing its media): its next
    /// height change animates. Anything else (a translation arriving, a decoded media ratio, a
    /// refresh) changes the height at once.
    func noteReaderRowChange(_ renderingID: TimelineRowRenderingIdentity) {
      readerRowChanges.insert(renderingID)
    }

    /// A native post row shows a press (`ReadingPress`); its tap gesture still opens the post,
    /// and nothing is ever selected. Hosted rows press their own SwiftUI controls.
    func collectionView(
      _ collectionView: UICollectionView, shouldHighlightItemAt indexPath: IndexPath
    ) -> Bool {
      guard let cell = collectionView.cellForItem(at: indexPath) as? TimelineNativePostCell,
        let post = cell.post
      else { return false }
      return !post.readOnlyHistory && post.id != nil && cell.contentView.isUserInteractionEnabled
    }

    func collectionView(
      _ collectionView: UICollectionView, shouldSelectItemAt indexPath: IndexPath
    ) -> Bool {
      false
    }

    /// The first rows to replace an empty state or the skeleton that was on screen for a moment
    /// crossfade in as one picture rather than appearing at once. Rows that arrive with the page
    /// (from its saved copy, during a push) just show.
    func crossfadeFirstRowsIfNeeded(_ items: [TimelineListItemID]) {
      guard items.contains(where: { $0.renderingIdentity != nil }) else {
        if rowlessSince == nil { rowlessSince = .now }
        return
      }
      defer { rowlessSince = nil }
      guard let since = rowlessSince, ContinuousClock.now - since > .milliseconds(100),
        collectionView.window != nil
      else { return }
      collectionView.crossfadeNextDraw()
    }

    /// The one entry for a visible row whose height changed in place, in either cell kind.
    ///
    /// The row is measured now, and the rows below shift as self-sizing would shift them: a row
    /// above the visible top keeps what is on screen in place. After the reader's own tap the
    /// row crossfades and the rows below move with `ReadingStyle.motion`, the row clipped to its
    /// moving bounds so new content does not spill over its neighbour; otherwise everything
    /// moves at once. An off-screen row is measured again when it scrolls in.
    func applyRowHeightChange(for itemID: TimelineListItemID) {
      guard isViewLoaded else { return }
      let byReader = itemID.renderingIdentity.flatMap { readerRowChanges.remove($0) } != nil
      guard let indexPath = dataSource.indexPath(for: itemID),
        layout.engine.mode(at: indexPath.item) != .gridTile,
        let cell = collectionView.cellForItem(at: indexPath),
        let attributes = layout.layoutAttributesForItem(at: indexPath)
      else {
        layout.invalidateItemHeight(itemID)
        layout.invalidateLayout()
        return
      }
      if cell is TimelineHostedCollectionCell {
        cell.contentView.layoutIfNeeded()
      }
      let height = cell.preferredLayoutAttributesFitting(attributes).size.height
      // A clip set in the tap (`prepareReaderRowChange`) goes when nothing animates; one set
      // for a running animation goes when it ends.
      guard let change = layout.heightChangeContext(height, for: itemID, at: indexPath) else {
        if byReader { cell.clipsToBounds = false }
        return
      }
      let reduceMotion = unsafe UIAccessibility.isReduceMotionEnabled
      if byReader, cell is TimelineNativePostCell {
        // Hosted rows began theirs in the tap (`prepareReaderRowChange`). The subviews take
        // their new frames now, so only the row's bounds and the rows below move.
        cell.contentView.crossfadeNextDraw()
        UIView.performWithoutAnimation { cell.layoutIfNeeded() }
      }
      if byReader, !change.compensatesOffset, !reduceMotion {
        cell.clipsToBounds = true
        UIView.animate(ReadingStyle.motion) {
          layout.invalidateLayout(with: change.context)
          collectionView.layoutIfNeeded()
        } completion: { [weak cell] in
          cell?.clipsToBounds = false
        }
      } else {
        if byReader { cell.clipsToBounds = false }
        layout.invalidateLayout(with: change.context)
        collectionView.layoutIfNeeded()
      }
      updateVisibleCellsAndEntries()
    }
  }
#endif
