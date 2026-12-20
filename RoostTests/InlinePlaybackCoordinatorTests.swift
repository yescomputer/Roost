import CoreGraphics
import Foundation
import Observation
import Synchronization
import Testing

@testable import RoostUI

@Suite(.serialized) @MainActor struct InlinePlaybackCoordinatorTests {
  private func makeRecord(
    model: InlinePlaybackModel,
    allowsAutoplay: Bool = true,
    frame: @escaping @MainActor () -> (frame: CGRect, clipRect: CGRect?)?
  ) -> TimelineInlinePlaybackCoordinator.TileRecord {
    TimelineInlinePlaybackCoordinator.TileRecord(
      id: model.id,
      itemID: nil,
      allowsAutoplay: allowsAutoplay,
      isCarouselCurrent: true,
      isManual: false,
      manualSequence: 0,
      isPaused: false,
      frameProvider: frame,
      hasLiveSession: { false },
      applyVisibility: { model.setVisibleInViewport($0) },
      applySelected: { model.setControllerSelected($0) },
      applySuspended: { model.setPlaybackSuspended($0) },
      applyOffscreen: { model.resetTileForOffscreen() },
      clearManualState: { model.clearManualRequest() })
  }

  @Test func selfSizingScrollDefersVisibilityChangesUntilAfterDequeue() async throws {
    let coordinator = TimelineInlinePlaybackCoordinator(clock: { 100 })
    coordinator.viewportProvider = { CGRect(x: 0, y: 0, width: 390, height: 800) }
    let model = InlinePlaybackModel()
    let frame = Mutex(CGRect(x: 0, y: 100, width: 350, height: 200))
    coordinator.register(makeRecord(model: model) { (frame.withLock { $0 }, nil) })
    coordinator.evaluateNow(forceImmediate: true)
    #expect(model.isVisibleInViewport)
    frame.withLock { $0.origin.y = -400 }
    coordinator.didScroll(offsetY: 450)
    coordinator.didScroll(offsetY: 500)
    #expect(model.isVisibleInViewport)
    try await waitForNativeFrame { !model.isVisibleInViewport }
    #expect(!model.isSelectedByController)
  }

  @Test func resetTileRecoversVisibilityAndSelectionWithoutMutatingUnchangedSibling() {
    let coordinator = TimelineInlinePlaybackCoordinator(clock: { 100 })
    coordinator.viewportProvider = { CGRect(x: 0, y: 0, width: 390, height: 800) }
    let primary = InlinePlaybackModel()
    let sibling = InlinePlaybackModel()
    let manualOnly = InlinePlaybackModel()

    coordinator.register(
      makeRecord(model: primary, allowsAutoplay: true) {
        (CGRect(x: 0, y: 300, width: 350, height: 200), nil)
      })
    coordinator.register(
      makeRecord(model: sibling, allowsAutoplay: true) {
        (CGRect(x: 0, y: 40, width: 350, height: 180), nil)
      })
    coordinator.evaluateNow(forceImmediate: true)
    #expect(primary.isVisibleInViewport && primary.isSelectedByController)
    #expect(sibling.isVisibleInViewport && !sibling.isSelectedByController)

    // 1. Reset without notifying coordinator recovers on re-evaluation; sibling stays untouched.
    let siblingChanged = Mutex(false)
    withObservationTracking {
      _ = sibling.isVisibleInViewport
      _ = sibling.isSelectedByController
    } onChange: {
      siblingChanged.withLock { $0 = true }
    }
    primary.resetTileForOffscreen()
    coordinator.evaluateNow(forceImmediate: true)
    #expect(primary.isVisibleInViewport && primary.isSelectedByController)
    #expect(!siblingChanged.withLock { $0 })

    // 2. Reset with tileDidReset clears active selection and recovers on re-evaluation.
    primary.resetTileForOffscreen()
    coordinator.tileDidReset(id: primary.id)
    #expect(coordinator.activeSelectedID == nil)
    coordinator.evaluateNow(forceImmediate: true)
    #expect(primary.isVisibleInViewport && primary.isSelectedByController)

    // 3. Manual-only tile recovers visibility (enabled play button) without auto-starting.
    coordinator.unregister(id: primary.id)
    coordinator.unregister(id: sibling.id)
    coordinator.register(
      makeRecord(model: manualOnly, allowsAutoplay: false) {
        (CGRect(x: 0, y: 300, width: 350, height: 200), nil)
      })
    coordinator.evaluateNow(forceImmediate: true)
    #expect(manualOnly.isVisibleInViewport && !manualOnly.isSelectedByController)
    manualOnly.resetTileForOffscreen()
    coordinator.evaluateNow(forceImmediate: true)
    #expect(manualOnly.isVisibleInViewport && !manualOnly.isSelectedByController)
    manualOnly.markManualPlay()
    coordinator.requestManualPlay(id: manualOnly.id)
    #expect(manualOnly.isSelectedByController)
  }

  @Test func reevaluationDoesNotReplayPausedCompletedHiddenSuspendedOffscreenOrEvictedTiles() {
    let coordinator = TimelineInlinePlaybackCoordinator(clock: { 100 })
    let pool = InlinePlaybackPool()
    coordinator.pool = pool
    coordinator.viewportProvider = { CGRect(x: 0, y: 0, width: 390, height: 800) }
    let tileFrame = Mutex(CGRect(x: 0, y: 300, width: 350, height: 200))

    let auto = InlinePlaybackModel()
    coordinator.register(
      makeRecord(model: auto, allowsAutoplay: true) { (tileFrame.withLock { $0 }, nil) })
    coordinator.evaluateNow(forceImmediate: true)
    #expect(auto.isSelectedByController)

    // User paused.
    auto.markManualPause()
    coordinator.tileDidPause(id: auto.id)
    coordinator.evaluateNow(forceImmediate: true)
    #expect(auto.isVisibleInViewport && !auto.isSelectedByController)

    // Completed finite video.
    auto.markManualPlay()
    coordinator.requestManualPlay(id: auto.id)
    #expect(auto.isSelectedByController)
    auto.markCompleted()
    coordinator.tileDidPause(id: auto.id)
    coordinator.evaluateNow(forceImmediate: true)
    #expect(auto.isVisibleInViewport && !auto.isSelectedByController)

    // Offscreen clears visibility and pause state; scrolling back on screen re-enables.
    tileFrame.withLock { $0 = CGRect(x: 0, y: 1200, width: 350, height: 200) }
    coordinator.evaluateNow(forceImmediate: true)
    #expect(!auto.isVisibleInViewport && !auto.isSelectedByController)
    tileFrame.withLock { $0 = CGRect(x: 0, y: 300, width: 350, height: 200) }
    coordinator.evaluateNow(forceImmediate: true)
    #expect(auto.isVisibleInViewport && auto.isSelectedByController)

    // Page hidden.
    coordinator.setPageVisibility(visible: false, playbackSuspended: false)
    coordinator.evaluateNow(forceImmediate: true)
    #expect(!auto.isVisibleInViewport && !auto.isSelectedByController)

    // Drawer / sheet suspended while visible.
    coordinator.setPageVisibility(visible: true, playbackSuspended: true)
    coordinator.evaluateNow(forceImmediate: true)
    #expect(!auto.isSelectedByController)
    coordinator.setPageVisibility(visible: true, playbackSuspended: false)

    // Pool eviction on a manual-only tile does not auto-replay on re-evaluation.
    coordinator.unregister(id: auto.id)
    let manual = InlinePlaybackModel()
    coordinator.register(
      makeRecord(model: manual, allowsAutoplay: false) { (tileFrame.withLock { $0 }, nil) })
    coordinator.evaluateNow(forceImmediate: true)
    manual.markManualPlay()
    coordinator.requestManualPlay(id: manual.id)
    #expect(manual.isSelectedByController)
    manual.clearManualRequest()
    coordinator.tileWasEvictedByPool(id: manual.id)
    coordinator.evaluateNow(forceImmediate: true)
    #expect(manual.isVisibleInViewport && !manual.isSelectedByController)
  }
}
