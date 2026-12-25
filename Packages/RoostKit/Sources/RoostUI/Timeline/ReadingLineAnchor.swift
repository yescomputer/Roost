import CoreGraphics
import Foundation
import RoostDomain
import RoostIdentity

/// Kept in memory with the visual anchor. The string shares storage with the rendered body.
/// Offsets refer to TextKit's UTF-16 coordinates, never to a different translation or edit.
nonisolated struct ReadingLineAnchor: Equatable, Sendable {
  let post: PostIdentity
  let text: String
  let character: Int
  let baseline: CGFloat

  static func capture(post: PostIdentity, text: String, lines: [PostTextLineMetrics], top: CGFloat)
    -> Self?
  {
    guard top >= 0, let last = lines.last, top <= last.rect.minY else { return nil }
    var lower = 0
    var upper = lines.count
    while lower < upper {
      let mid = (lower + upper) / 2
      if lines[mid].rect.minY < top { lower = mid + 1 } else { upper = mid }
    }
    guard lower < lines.count, let line = lines[lower...].first(where: { $0.charLength > 0 }) else {
      return nil
    }
    return Self(
      post: post, text: text, character: line.charLocation, baseline: line.baselineY - top)
  }

  func offset(post: PostIdentity, text: String, lines: [PostTextLineMetrics]) -> CGFloat? {
    guard self.post == post, self.text.utf8.elementsEqual(text.utf8),
      let line = lines.first(where: {
        $0.charLocation <= character && character - $0.charLocation < $0.charLength
      })
    else { return nil }
    return line.baselineY - baseline
  }
}

#if canImport(UIKit)
  import SwiftUI
  import UIKit

  @MainActor protocol ReadingLineProviding: AnyObject {
    func readingLine(at offset: CGFloat) -> ReadingLineAnchor?
    func readingOffset(_ anchor: ReadingLineAnchor) -> CGFloat?
  }

  /// The detail body is selectable. Keep only weak links from the cell to its two TextKit views.
  final class ReadingBodyTextView: UITextView {
    var readingLayout: PostTextLayout?
    override func didMoveToWindow() {
      super.didMoveToWindow()
      if window != nil { registerInRow() }
    }

    func registerInRow() {
      var ancestor = superview
      while let view = ancestor {
        if let row = view as? TimelineHostedCollectionCell {
          if accessibilityIdentifier == "post-detail" { row.detailBody = self }
          if accessibilityIdentifier == "post-bilingual-translation" {
            row.detailTranslation = self
          }
          return
        }
        ancestor = view.superview
      }
    }
  }

  extension TimelineHostedCollectionCell: ReadingLineProviding {
    private var detailPost: PostIdentity? {
      guard case .row(.focal(let query, _)) = hostedItemID, let id = query.owner else { return nil }
      return PostIdentity(postID: id)
    }

    func readingLine(at offset: CGFloat) -> ReadingLineAnchor? {
      guard let post = detailPost else { return nil }
      for case let view? in [detailBody, detailTranslation] where view.isDescendant(of: self) {
        let top = offset - view.convert(view.bounds, to: self).minY
        if let layout = view.readingLayout, top >= 0, top < layout.height {
          return ReadingLineAnchor.capture(
            post: post, text: layout.plainText, lines: layout.lines, top: top)
        }
      }
      return nil
    }

    func readingOffset(_ anchor: ReadingLineAnchor) -> CGFloat? {
      guard let post = detailPost else { return nil }
      for case let view? in [detailBody, detailTranslation] where view.isDescendant(of: self) {
        if let layout = view.readingLayout,
          let top = anchor.offset(post: post, text: layout.plainText, lines: layout.lines)
        {
          return max(0, view.convert(view.bounds, to: self).minY + top)
        }
      }
      return nil
    }
  }

  extension TimelineNativePostCell: ReadingLineProviding {
    func readingLine(at offset: CGFloat) -> ReadingLineAnchor? {
      guard let layout = cachedLayout, let post = post?.id else { return nil }
      for (rect, text) in [
        (layout.bodyRect, layout.bodyLayout), (layout.bilingualTextRect, layout.bilingualLayout),
      ] {
        if let rect, let text, offset >= rect.minY, offset < rect.maxY {
          return ReadingLineAnchor.capture(
            post: post, text: text.plainText, lines: text.lines, top: offset - rect.minY)
        }
      }
      return nil
    }

    func readingOffset(_ anchor: ReadingLineAnchor) -> CGFloat? {
      guard let layout = cachedLayout, let post = post?.id else { return nil }
      for (rect, text) in [
        (layout.bodyRect, layout.bodyLayout), (layout.bilingualTextRect, layout.bilingualLayout),
      ] {
        if let rect, let text,
          let local = anchor.offset(post: post, text: text.plainText, lines: text.lines)
        {
          return max(0, rect.minY + local)
        }
      }
      return nil
    }
  }

  extension TimelineCollectionViewController {
    func visiblePostCell(_ id: TimelineListItemID) -> (any ReadingLineProviding)? {
      guard scrollPhase == .idle, !restoreStateMachine.isUserInteracting,
        let path = dataSource.indexPath(for: id),
        let cell = collectionView.cellForItem(at: path)
      else { return nil }
      if let native = cell as? TimelineNativePostCell, native.boundItemID == id { return native }
      if let hosted = cell as? TimelineHostedCollectionCell, hosted.hostedItemID == id {
        return hosted
      }
      return nil
    }

    func reflowOffset(_ anchor: TimelineVisualAnchor, height: CGFloat) -> CGFloat {
      if let line = anchor.readingLine,
        let offset = visiblePostCell(anchor.itemID)?.readingOffset(line)
      {
        return min(height, offset)
      }
      return anchor.resolvedOffset(forItemHeight: height, useFraction: true)
    }

    func preserveLineAfterChange(_ line: ReadingLineAnchor?, in id: TimelineListItemID) {
      guard let line, let cell = visiblePostCell(id), let offset = cell.readingOffset(line),
        let frame = layout.frame(for: id)
      else { return }
      let target = clampedContentOffsetY(forVisibleTop: frame.minY + offset)
      if abs(collectionView.contentOffset.y - target) > 0.5 {
        collectionView.setContentOffset(CGPoint(x: 0, y: target), animated: false)
      }
      recordStableVisualAnchorIfReady()
    }
  }
#endif
