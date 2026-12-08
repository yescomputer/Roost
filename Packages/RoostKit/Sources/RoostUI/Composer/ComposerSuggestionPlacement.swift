public import CoreGraphics
import Foundation

/// Where composer completion suggestions appear relative to the active editing line.
public nonisolated enum ComposerSuggestionPlacement: Sendable, Equatable {
  public nonisolated enum Edge: Sendable, Equatable { case belowCaret, aboveCaret }
  case anchored(frame: CGRect, edge: Edge)
  case inlineFallback
}

/// Computes an anchored popover frame near the active editing line within the keyboard-free
/// composer viewport, flipping above the caret when near the keyboard and falling back to the
/// inline list at accessibility text sizes or when vertical/horizontal space is insufficient.
public nonisolated enum ComposerSuggestionLayout {
  public static let rowHeight: CGFloat = 44
  public static let verticalGap: CGFloat = 6
  public static let horizontalInset: CGFloat = 16
  public static let verticalMargin: CGFloat = 8
  public static let headerHeight: CGFloat = 24
  public static let containerPadding: CGFloat = 8
  public static let maxVisibleRows = 4
  public static let preferredWidth: CGFloat = 280
  public static let minimumWidth: CGFloat = 200

  public static func resolve(
    viewportSize: CGSize,
    caretRectInViewport: CGRect?,
    candidateCount: Int,
    isAccessibilitySize: Bool
  ) -> ComposerSuggestionPlacement {
    guard candidateCount > 0, !isAccessibilitySize,
      viewportSize.width >= minimumWidth + horizontalInset * 2,
      viewportSize.height > 0,
      let caret = caretRectInViewport,
      caret.height > 0,
      caret.minY.isFinite, caret.maxY.isFinite, caret.minX.isFinite,
      caret.maxY >= 0, caret.minY <= viewportSize.height
    else { return .inlineFallback }

    let visibleTop = max(0, caret.minY)
    let visibleBottom = min(viewportSize.height, caret.maxY)
    let visibleCaret = CGRect(
      x: caret.minX,
      y: visibleTop,
      width: max(1, caret.width),
      height: max(1, visibleBottom - visibleTop))

    let shownRows = min(candidateCount, maxVisibleRows)
    let desiredHeight =
      containerPadding * 2 + headerHeight + CGFloat(shownRows) * rowHeight
    let minimumUsableHeight: CGFloat =
      candidateCount == 1
      ? containerPadding * 2 + headerHeight + rowHeight
      : containerPadding * 2 + headerHeight + rowHeight * 1.5
    let maxAllowedHeight = min(desiredHeight, max(minimumUsableHeight, viewportSize.height * 0.6))

    let spaceBelow = viewportSize.height - visibleCaret.maxY - verticalGap - verticalMargin
    let spaceAbove = visibleCaret.minY - verticalGap - verticalMargin

    let width = min(preferredWidth, viewportSize.width - horizontalInset * 2)
    let maxOriginX = max(horizontalInset, viewportSize.width - horizontalInset - width)
    let originX = min(maxOriginX, max(horizontalInset, visibleCaret.minX))

    if spaceBelow >= minimumUsableHeight {
      let height = min(maxAllowedHeight, spaceBelow)
      guard height >= minimumUsableHeight else { return .inlineFallback }
      let originY = visibleCaret.maxY + verticalGap
      return .anchored(
        frame: CGRect(x: originX, y: originY, width: width, height: height),
        edge: .belowCaret)
    }
    if spaceAbove >= minimumUsableHeight {
      let height = min(maxAllowedHeight, spaceAbove)
      guard height >= minimumUsableHeight else { return .inlineFallback }
      let originY = visibleCaret.minY - verticalGap - height
      return .anchored(
        frame: CGRect(x: originX, y: originY, width: width, height: height),
        edge: .aboveCaret)
    }
    return .inlineFallback
  }
}
