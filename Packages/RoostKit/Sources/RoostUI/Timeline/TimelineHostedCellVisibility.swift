import Foundation
import Observation
import SwiftUI

/// Controller-driven visibility bridge injected into hosted `UICollectionView` cells via
/// `PostContextScope.hostedCellVisibility`.
///
/// Inside `UIHostingConfiguration`, SwiftUI's `.onScrollVisibilityChange` does not reliably emit
/// `false` when a cell leaves the viewport or enters UIKit's reuse pool. This object updates
/// discrete visibility flags only when thresholds are crossed (avoiding per-pixel invalidations)
/// and invokes registered synchronous cleanup closures immediately on `endDisplay()` so post
/// exposure timers and inline `AVPlayer` sessions terminate deterministically when a cell leaves
/// the screen.
@MainActor @Observable final class TimelineHostedCellVisibility {
  private(set) var isDisplayed = false
  private(set) var isVisibleAtTenth = false
  private(set) var isVisibleAtHalf = false

  @ObservationIgnored private var offscreenCleanups: [UUID: @MainActor () -> Void] = [:]
  @ObservationIgnored private var needsOffscreenCleanup = false

  func update(displayed: Bool, fraction: Double) {
    guard displayed else {
      endDisplay()
      return
    }
    if !isDisplayed { isDisplayed = true }
    needsOffscreenCleanup = true
    let nextTenth = TimelineVisibilityCalculator.isVisibleForTranslation(fraction: fraction)
    let nextHalf = TimelineVisibilityCalculator.isVisibleForExposureAndMedia(fraction: fraction)
    if isVisibleAtTenth != nextTenth { isVisibleAtTenth = nextTenth }
    if isVisibleAtHalf != nextHalf { isVisibleAtHalf = nextHalf }
  }

  /// Deterministically ends display and fires all synchronous offscreen cleanups immediately.
  /// Idempotent once display has already ended so repeated overlay/inactive passes cannot
  /// re-trigger SwiftUI observation invalidations in hosted cells.
  func endDisplay() {
    let shouldRunCleanups =
      isDisplayed || isVisibleAtTenth || isVisibleAtHalf || needsOffscreenCleanup
    if isDisplayed { isDisplayed = false }
    if isVisibleAtTenth { isVisibleAtTenth = false }
    if isVisibleAtHalf { isVisibleAtHalf = false }
    needsOffscreenCleanup = false
    guard shouldRunCleanups, !offscreenCleanups.isEmpty else { return }
    let callbacks = Array(offscreenCleanups.values)
    for callback in callbacks {
      callback()
    }
  }

  func registerOffscreenCleanup(id: UUID, _ cleanup: @escaping @MainActor () -> Void) {
    offscreenCleanups[id] = cleanup
    if isDisplayed { needsOffscreenCleanup = true }
  }

  func unregisterOffscreenCleanup(id: UUID) {
    offscreenCleanups.removeValue(forKey: id)
  }
}

/// Bridges visibility for both the UIKit-hosted cell path (controller-driven with synchronous
/// offscreen teardown) and the legacy SwiftUI `ScrollView` path (`.onScrollVisibilityChange`).
struct TimelineCellVisibilityModifier: ViewModifier {
  enum Threshold {
    case tenth
    case half

    var value: Double {
      switch self {
      case .tenth: 0.1
      case .half: 0.5
      }
    }

    @MainActor func isVisible(in cell: TimelineHostedCellVisibility) -> Bool {
      switch self {
      case .tenth: cell.isVisibleAtTenth
      case .half: cell.isVisibleAtHalf
      }
    }
  }

  let threshold: Threshold
  let onVisibilityChange: @MainActor (Bool) -> Void
  let onImmediateOffscreen: @MainActor () -> Void
  @Environment(\.postContext.hostedCellVisibility) private var hostedVisibility
  @State private var cleanupID = UUID()

  func body(content: Content) -> some View {
    if let hostedVisibility {
      let visible = threshold.isVisible(in: hostedVisibility)
      content
        .onChange(of: visible, initial: true) { _, next in
          onVisibilityChange(next)
        }
        .onAppear {
          hostedVisibility.registerOffscreenCleanup(id: cleanupID) {
            onVisibilityChange(false)
            onImmediateOffscreen()
          }
        }
        .onDisappear {
          hostedVisibility.unregisterOffscreenCleanup(id: cleanupID)
        }
    } else {
      content.onScrollVisibilityChange(threshold: threshold.value) { visible in
        onVisibilityChange(visible)
      }
    }
  }
}
