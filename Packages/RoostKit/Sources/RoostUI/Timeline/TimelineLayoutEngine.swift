import CoreGraphics
import Foundation

/// Layout geometry mode for a single item inside `TimelineColumnLayoutEngine`.
nonisolated enum TimelineListItemLayoutMode: Equatable, Sendable {
  case fullWidth
  case gridTile
}

/// Pure metrics for centered multi-column media grid runs constrained to the reading width.
nonisolated struct TimelineGridMetrics: Equatable, Sendable {
  let columns: Int
  let spacing: CGFloat
  let maxWidth: CGFloat

  static let mediaGrid = Self(columns: 3, spacing: 4, maxWidth: ReadingStyle.readingWidth)

  func gridWidth(for containerWidth: CGFloat) -> CGFloat {
    min(max(1, containerWidth.isFinite ? containerWidth : 1), maxWidth)
  }

  func columnWidth(for containerWidth: CGFloat) -> CGFloat {
    let resolvedGridWidth = gridWidth(for: containerWidth)
    let count = max(1, columns)
    let totalSpacing = spacing * CGFloat(max(0, count - 1))
    return max(1, (resolvedGridWidth - totalSpacing) / CGFloat(count))
  }

  func originX(for containerWidth: CGFloat) -> CGFloat {
    let resolvedWidth = max(1, containerWidth.isFinite ? containerWidth : 1)
    let resolvedGridWidth = gridWidth(for: resolvedWidth)
    return max(0, (resolvedWidth - resolvedGridWidth) / 2)
  }
}

/// Where the single sticky section-controls supplementary view sits naturally in the list.
nonisolated enum TimelineStickyPlacement: Equatable, Sendable {
  case none
  case atTop
  case afterItem(Int)
}

/// Incremental mixed full-width + multi-column grid vertical layout engine with optional
/// sticky supplementary space reservation.
///
/// Rebuilds frames only from the earliest modified index onward on single-row self-sizing
/// updates (`O(n - index)`), and answers rect intersection queries in `O(log n + k)` even when
/// contiguous 3-column grid rows share identical `minY` / `maxY`.
nonisolated struct TimelineColumnLayoutEngine: Equatable, Sendable {
  private(set) var items: [TimelineListItemID] = []
  private(set) var modes: [TimelineListItemLayoutMode] = []
  private(set) var frames: [CGRect] = []
  private(set) var width: CGFloat = 0
  private(set) var contentHeight: CGFloat = 0
  private(set) var stickyPlacement: TimelineStickyPlacement = .none
  private(set) var stickyNaturalY: CGFloat = 0
  private(set) var stickyHeight: CGFloat = 0
  private var indexByID: [TimelineListItemID: Int] = [:]
  private(set) var lastRecomputedRange: Range<Int> = 0..<0

  var count: Int { frames.count }

  var hasStickySectionControls: Bool {
    stickyPlacement != .none
  }

  func index(of id: TimelineListItemID) -> Int? {
    indexByID[id]
  }

  func mode(at index: Int) -> TimelineListItemLayoutMode {
    modes.indices.contains(index) ? modes[index] : .fullWidth
  }

  func frame(for id: TimelineListItemID) -> CGRect? {
    guard let idx = indexByID[id], frames.indices.contains(idx) else { return nil }
    return frames[idx]
  }

  func frame(at index: Int) -> CGRect? {
    frames.indices.contains(index) ? frames[index] : nil
  }

  /// Natural (unpinned) frame of the sticky supplementary view, or `nil` when absent.
  var stickyNaturalFrame: CGRect? {
    guard stickyPlacement != .none, stickyHeight > 0 else { return nil }
    return CGRect(x: 0, y: stickyNaturalY, width: width, height: stickyHeight)
  }

  /// Rebuilds frames for `items` at `width` with optional per-item modes and sticky supplementary.
  mutating func rebuild(
    items: [TimelineListItemID],
    modes: [TimelineListItemLayoutMode]? = nil,
    width: CGFloat,
    gridMetrics: TimelineGridMetrics = .mediaGrid,
    stickyPlacement: TimelineStickyPlacement = .none,
    stickyHeight: CGFloat = 0,
    heightProvider: (TimelineListItemID) -> CGFloat
  ) {
    let resolvedWidth = max(1, width.isFinite ? width : 1)
    let resolvedModes: [TimelineListItemLayoutMode]
    if let modes, modes.count == items.count {
      resolvedModes = modes
    } else {
      resolvedModes = Array(repeating: .fullWidth, count: items.count)
    }

    let resolvedPlacement: TimelineStickyPlacement = {
      switch stickyPlacement {
      case .none: return .none
      case .atTop: return .atTop
      case .afterItem(let idx):
        return items.indices.contains(idx) ? .afterItem(idx) : .atTop
      }
    }()
    let resolvedStickyHeight: CGFloat =
      resolvedPlacement == .none
      ? 0 : max(1, stickyHeight.isFinite && stickyHeight > 0 ? stickyHeight : 56)

    self.items = items
    self.modes = resolvedModes
    self.width = resolvedWidth
    self.stickyPlacement = resolvedPlacement
    self.stickyHeight = resolvedStickyHeight
    self.stickyNaturalY = 0
    frames.removeAll(keepingCapacity: true)
    frames.reserveCapacity(items.count)
    indexByID.removeAll(keepingCapacity: true)
    indexByID.reserveCapacity(items.count)

    let columns = max(1, gridMetrics.columns)
    let tileWidth = gridMetrics.columnWidth(for: resolvedWidth)
    let tileHeight = tileWidth
    let gridOriginX = gridMetrics.originX(for: resolvedWidth)

    var y: CGFloat = 0
    if resolvedPlacement == .atTop {
      stickyNaturalY = 0
      y += resolvedStickyHeight
    }

    var gridColumn = 0
    var inGridRun = false

    func finishGridRunIfNeeded() {
      if gridColumn > 0 {
        y += tileHeight
        gridColumn = 0
      }
      inGridRun = false
    }

    for (idx, id) in items.enumerated() {
      indexByID[id] = idx
      switch resolvedModes[idx] {
      case .fullWidth:
        finishGridRunIfNeeded()
        let h = max(1, heightProvider(id))
        frames.append(CGRect(x: 0, y: y, width: resolvedWidth, height: h))
        y += h
        if case .afterItem(let anchorIdx) = resolvedPlacement, anchorIdx == idx {
          stickyNaturalY = y
          y += resolvedStickyHeight
        }

      case .gridTile:
        if gridColumn == 0 {
          if inGridRun {
            y += gridMetrics.spacing
          }
          inGridRun = true
        }
        let x = gridOriginX + CGFloat(gridColumn) * (tileWidth + gridMetrics.spacing)
        frames.append(CGRect(x: x, y: y, width: tileWidth, height: tileHeight))
        gridColumn += 1
        if gridColumn == columns {
          y += tileHeight
          gridColumn = 0
        }
      }
    }

    finishGridRunIfNeeded()
    contentHeight = y
    lastRecomputedRange = 0..<items.count
  }

  /// Updates a single full-width item's height and shifts only frames (and sticky position)
  /// strictly below it (`O(n - index)`). Returns the height delta (`newHeight - oldHeight`).
  @discardableResult
  mutating func updateHeight(at index: Int, height: CGFloat) -> CGFloat {
    guard frames.indices.contains(index), modes[index] == .fullWidth,
      height.isFinite, height > 0
    else { return 0 }
    let oldHeight = frames[index].size.height
    let delta = height - oldHeight
    guard abs(delta) > 0.001 else {
      lastRecomputedRange = index..<index
      return 0
    }
    frames[index].size.height = height
    if case .afterItem(let anchorIdx) = stickyPlacement, index <= anchorIdx {
      stickyNaturalY += delta
    }
    if index + 1 < frames.count {
      for j in (index + 1)..<frames.count {
        frames[j].origin.y += delta
      }
    }
    contentHeight = max(0, contentHeight + delta)
    lastRecomputedRange = index..<frames.count
    return delta
  }

  /// Updates the sticky supplementary view's measured height and shifts all items below it.
  @discardableResult
  mutating func updateStickyHeight(_ height: CGFloat) -> CGFloat {
    guard stickyPlacement != .none, height.isFinite, height > 0 else { return 0 }
    let delta = height - stickyHeight
    guard abs(delta) > 0.001 else {
      lastRecomputedRange = 0..<0
      return 0
    }
    stickyHeight = height
    let firstBelow: Int
    switch stickyPlacement {
    case .none:
      return 0
    case .atTop:
      firstBelow = 0
    case .afterItem(let anchorIdx):
      firstBelow = min(frames.count, anchorIdx + 1)
    }
    if firstBelow < frames.count {
      for j in firstBelow..<frames.count {
        frames[j].origin.y += delta
      }
    }
    contentHeight = max(0, contentHeight + delta)
    lastRecomputedRange = firstBelow..<frames.count
    return delta
  }

  /// Returns the contiguous range of item indices whose frames intersect `rect` via binary search.
  /// Works identically for full-width rows and multi-column grid rows because `minY` and `maxY`
  /// remain monotonically non-decreasing across indices.
  func visibleIndexRange(in rect: CGRect) -> Range<Int> {
    guard !frames.isEmpty, rect.height > 0 else { return 0..<0 }
    let minY = rect.minY
    let maxY = rect.maxY

    // First index where frame.maxY > minY.
    var low = 0
    var high = frames.count
    while low < high {
      let mid = low + (high - low) / 2
      if frames[mid].maxY <= minY {
        low = mid + 1
      } else {
        high = mid
      }
    }
    let start = low
    guard start < frames.count else { return frames.count..<frames.count }

    // First index >= start where frame.minY >= maxY.
    low = start
    high = frames.count
    while low < high {
      let mid = low + (high - low) / 2
      if frames[mid].minY < maxY {
        low = mid + 1
      } else {
        high = mid
      }
    }
    return start..<low
  }
}
