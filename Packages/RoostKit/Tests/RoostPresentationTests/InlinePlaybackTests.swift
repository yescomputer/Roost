import AVFoundation
import Foundation
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostProtocol
import SwiftUI
import Testing

@testable import RoostUI

@MainActor struct InlinePlaybackTests {
  private let owner = AccountRef(id: AccountID(userID: "reader"), sessionGeneration: 1)
  private let environment = MediaEnvironment(
    isExpensive: false, isConstrained: false, isLowPower: false)
  private func media(_ kind: MediaKind = .video, url: String = "https://example.test/video.mp4")
    throws -> Media
  { try playbackMedia(kind, id: "media", url: url) }
  @Test func firstFrameAndControlCallbacksBelongToTheirSession() async throws {
    let first = PlaybackSessionDouble()
    let next = PlaybackSessionDouble()
    var sessions = [first, next]
    let model = InlinePlaybackModel { _ in sessions.removeFirst() }
    let pool = InlinePlaybackPool()
    await model.start(
      media: try media(), owner: owner, images: ImageAccessDouble(), pool: pool,
      environment: environment)
    let oldToken = model.generation
    let oldControl = first.onControl
    #expect(model.phase == .preparing && !model.firstFrameReady)
    model.readyForDisplay(true, generation: oldToken)
    #expect(model.phase == .playing)
    first.onControl?(.waiting)
    #expect(model.phase == .buffering)
    first.onControl?(.paused)
    #expect(model.phase == .paused)
    await model.start(
      media: try media(url: "https://example.test/replacement.mp4"),
      owner: owner, images: ImageAccessDouble(), pool: pool,
      environment: environment)
    oldControl?(.playing)
    model.readyForDisplay(true, generation: oldToken)
    #expect(!model.firstFrameReady)
    next.onControl?(.playing)
    model.readyForDisplay(true, generation: model.generation)
    #expect(model.phase == .playing)
    model.stop()
  }

  /// A quality, network or Low Power change on the same stream adjusts the live item: no new
  /// session, no stop, and a cancelled restart of the kept session keeps it.
  @Test func aNewCeilingOnTheSameStreamUpdatesTheLiveSessionInPlace() async throws {
    var created = 0
    let session = PlaybackSessionDouble()
    let model = InlinePlaybackModel { _ in
      created += 1
      return session
    }
    let pool = InlinePlaybackPool()
    let media = try media()
    await model.start(
      media: media, owner: owner, images: ImageAccessDouble(), pool: pool,
      environment: environment, quality: .standard)
    await model.start(
      media: media, owner: owner, images: ImageAccessDouble(), pool: pool,
      environment: environment, quality: .low)
    #expect(created == 1 && session.stopped == 0)
    #expect(session.updated.last?.preferredShortEdge == 360)
    let cancelled = Task {
      await model.start(
        media: media, owner: owner, images: ImageAccessDouble(), pool: pool,
        environment: environment, quality: .low)
    }
    cancelled.cancel()
    await cancelled.value
    #expect(session.stopped == 0 && model.phase != .idle)
    // A temporary cover pauses the kept session instead of ending it.
    model.suspend()
    #expect(session.stopped == 0 && model.phase != .idle)
    model.stop()
    #expect(session.stopped == 1)
  }

  @Test func anotherTileReleasesThePreviousPlayerAndStoppingIsIdempotent() async throws {
    let pool = InlinePlaybackPool()
    let first = PlaybackSessionDouble()
    let second = PlaybackSessionDouble()
    let a = InlinePlaybackModel { _ in first }
    let b = InlinePlaybackModel { _ in second }
    await a.start(
      media: try media(), owner: owner, images: ImageAccessDouble(), pool: pool,
      environment: environment)
    #expect(first.played == 1)
    await b.start(
      media: try media(), owner: owner, images: ImageAccessDouble(), pool: pool,
      environment: environment)
    #expect(first.stopped == 1)
    #expect(a.phase == .idle)
    #expect(b.phase == .preparing)
    b.stop()
    b.stop()
    #expect(second.stopped == 1)
    #expect(b.player == nil)
  }
  @Test(.timeLimit(.minutes(1))) func offscreenWhileAuthorizingCannotCreateALatePlayer()
    async throws
  {
    let images = ImageAccessDouble()
    await images.hold()
    var events = await images.stream().makeAsyncIterator()
    let session = PlaybackSessionDouble()
    let model = InlinePlaybackModel { _ in session }
    let pool = InlinePlaybackPool()
    let media = try media()
    let task = Task {
      await model.start(
        media: media, owner: owner, images: images, pool: pool, environment: environment)
    }
    _ = await events.next()
    model.stop()
    await images.release()
    await task.value
    #expect(session.played == 0)
    #expect(model.phase == .idle)
  }
  @Test func gifPlanLoopsMutedAndEndEventsReleaseVideoResources() async throws {
    let session = PlaybackSessionDouble()
    var captured: PlaybackPlan?
    let model = InlinePlaybackModel { plan in
      captured = plan
      return session
    }
    await model.start(
      media: try media(.animatedGIF), owner: owner, images: ImageAccessDouble(),
      pool: InlinePlaybackPool(), environment: environment)
    #expect(captured?.loops == true)
    #expect(captured?.startsMuted == true)
    session.onEnd?()
    #expect(session.stopped == 1)
    #expect(model.phase == .idle)
  }
  @Test func unsafeMediaAndRejectedAccountAccessNeverCreateAPlayer() async throws {
    let session = PlaybackSessionDouble()
    let model = InlinePlaybackModel { _ in session }
    let pool = InlinePlaybackPool()
    await model.start(
      media: try media(url: "http://example.test/video.mp4"), owner: owner,
      images: ImageAccessDouble(), pool: pool, environment: environment)
    #expect(model.phase == .failed)
    let denied = ImageAccessDouble()
    await denied.reject()
    await model.start(
      media: try media(), owner: owner, images: denied, pool: pool, environment: environment)
    #expect(model.phase == .failed)
    #expect(session.played == 0)
  }
  @Test func itemFailureReleasesThePlayerAndLateEndDoesNotClearTheError() async throws {
    let session = PlaybackSessionDouble()
    let model = InlinePlaybackModel { _ in session }
    let pool = InlinePlaybackPool()
    await model.start(
      media: try media(), owner: owner, images: ImageAccessDouble(), pool: pool,
      environment: environment)
    let lateEnd = session.onEnd
    session.onFailure?()
    #expect(model.phase == .failed)
    #expect(model.player == nil)
    #expect(session.stopped == 1)
    lateEnd?()
    #expect(model.phase == .failed)
  }
  @Test func poolOwnershipPreventsInactiveListFromClearingActiveListSelection() {
    let pool = InlinePlaybackPool()
    let listA = UUID()
    let listB = UUID()
    let tile1 = UUID()
    let tile2 = UUID()

    pool.setSelected(tile1, owner: listA)
    #expect(pool.selected == tile1)

    // Another active list takes selection ownership; the old list clearing itself must not wipe it.
    pool.setSelected(tile2, owner: listB)
    #expect(pool.selected == tile2)
    pool.clearOwner(listA)
    #expect(pool.selected == tile2)

    pool.clearOwner(listB)
    #expect(pool.selected == nil)
  }

  @Test func selectorChoosesClosestToCenterMeetsThresholdAndBreaksTiesDeterministically() {
    let viewport = CGRect(x: 0, y: 0, width: 390, height: 800)  // centerY = 400
    let topID = UUID()
    let centerID = UUID()
    let bottomID = UUID()

    // Two candidates both >= 50% visible: the one closer to center (400) wins over the higher one.
    let result1 = InlinePlaybackSelector.select(
      from: [
        InlinePlaybackCandidate(id: topID, frame: CGRect(x: 16, y: 20, width: 358, height: 200)),
        InlinePlaybackCandidate(
          id: centerID, frame: CGRect(x: 16, y: 310, width: 358, height: 200)),
      ],
      viewport: viewport)
    #expect(result1.selectedID == centerID)
    #expect(result1.visibleIDs == [topID, centerID])
    #expect(!result1.isManualSelection)

    // Scrolling up so the top candidate is now closest to viewport center switches selection.
    let scrolledViewport = CGRect(x: 0, y: -260, width: 390, height: 800)  // centerY = 140
    let result2 = InlinePlaybackSelector.select(
      from: [
        InlinePlaybackCandidate(id: topID, frame: CGRect(x: 16, y: 20, width: 358, height: 200)),
        InlinePlaybackCandidate(
          id: centerID, frame: CGRect(x: 16, y: 310, width: 358, height: 200)),
      ],
      viewport: scrolledViewport)
    #expect(result2.selectedID == topID)

    // Candidate below the 50% visibility threshold is excluded even if no other candidate exists.
    let barelyVisible = InlinePlaybackSelector.select(
      from: [
        InlinePlaybackCandidate(id: topID, frame: CGRect(x: 16, y: -110, width: 358, height: 200))
      ],
      viewport: viewport)
    #expect(barelyVisible.selectedID == nil)
    #expect(barelyVisible.visibleIDs.isEmpty)

    // Exact 50% visibility qualifies.
    let halfVisible = InlinePlaybackSelector.select(
      from: [
        InlinePlaybackCandidate(id: topID, frame: CGRect(x: 16, y: -100, width: 358, height: 200))
      ],
      viewport: viewport)
    #expect(halfVisible.selectedID == topID)

    // Tie-breaking: equidistant from viewport center (midY 300 vs 500 around center 400) picks higher.
    let tieResult = InlinePlaybackSelector.select(
      from: [
        InlinePlaybackCandidate(
          id: bottomID, frame: CGRect(x: 16, y: 400, width: 358, height: 200)),
        InlinePlaybackCandidate(id: topID, frame: CGRect(x: 16, y: 200, width: 358, height: 200)),
      ],
      viewport: viewport)
    #expect(tieResult.selectedID == topID)

    // Non-current carousel item or horizontally clipped item is excluded.
    let carouselExcluded = InlinePlaybackSelector.select(
      from: [
        InlinePlaybackCandidate(
          id: centerID, frame: CGRect(x: 16, y: 300, width: 358, height: 200),
          isCarouselCurrent: false),
        InlinePlaybackCandidate(
          id: bottomID, frame: CGRect(x: 360, y: 300, width: 300, height: 200),
          clipRect: CGRect(x: 16, y: 300, width: 358, height: 200)),
      ],
      viewport: viewport)
    #expect(carouselExcluded.selectedID == nil)
    #expect(carouselExcluded.visibleIDs.isEmpty)
  }

  @Test func selectorHonorsManualPriorityAndPreventsAutoReplayOfPausedTiles() {
    let viewport = CGRect(x: 0, y: 0, width: 390, height: 800)
    let topID = UUID()
    let centerID = UUID()

    // Manual play on top tile overrides closer-to-center tile while top stays visible.
    let manualWins = InlinePlaybackSelector.select(
      from: [
        InlinePlaybackCandidate(
          id: topID, frame: CGRect(x: 16, y: 20, width: 358, height: 200),
          isManual: true, manualSequence: 1, allowsAutoplay: false),
        InlinePlaybackCandidate(
          id: centerID, frame: CGRect(x: 16, y: 300, width: 358, height: 200),
          allowsAutoplay: true),
      ],
      viewport: viewport)
    #expect(manualWins.selectedID == topID)
    #expect(manualWins.isManualSelection)

    // Once the manual tile scrolls below 50%, automatic selection takes over for the center tile.
    let manualOffscreen = InlinePlaybackSelector.select(
      from: [
        InlinePlaybackCandidate(
          id: topID, frame: CGRect(x: 16, y: -120, width: 358, height: 200),
          isManual: true, manualSequence: 1),
        InlinePlaybackCandidate(
          id: centerID, frame: CGRect(x: 16, y: 300, width: 358, height: 200)),
      ],
      viewport: viewport)
    #expect(manualOffscreen.selectedID == centerID)
    #expect(!manualOffscreen.isManualSelection)

    // Manually paused (or completed) tile is never automatically re-selected.
    let pausedOnly = InlinePlaybackSelector.select(
      from: [
        InlinePlaybackCandidate(
          id: centerID, frame: CGRect(x: 16, y: 300, width: 358, height: 200),
          isPaused: true, allowsAutoplay: true)
      ],
      viewport: viewport)
    #expect(pausedOnly.selectedID == nil)
    #expect(pausedOnly.visibleIDs == [centerID])
  }

  @Test func scrollGateStartsImmediatelyWhenSettledOrManualAndDefersFastScroll() {
    var gate = InlinePlaybackScrollGate()

    // Initial page mount waits one unified dwell so all initial cells finish layout before
    // choosing the true center-most video; once settled, stationary lists start immediately.
    #expect(
      gate.decision(isManual: false, isResumingLiveSession: false, now: 10.0)
        == .dwell(InlinePlaybackScrollGate.slowScrollDwell))
    gate.didSettle()
    #expect(
      gate.decision(isManual: false, isResumingLiveSession: false, now: 10.0) == .startNow)

    // Fast programmatic scroll (> 600 pt/s) defers automatic start, while manual & resume stay immediate.
    gate.didScroll(offsetY: 0, now: 10.0)
    gate.didScroll(offsetY: 200, now: 10.016)  // ~12,500 pt/s
    #expect(gate.velocityPointsPerSecond > InlinePlaybackScrollGate.fastVelocityThreshold)
    #expect(
      gate.decision(isManual: false, isResumingLiveSession: false, now: 10.02)
        == .deferWhileFast(InlinePlaybackScrollGate.slowScrollDwell))
    #expect(
      gate.decision(isManual: true, isResumingLiveSession: false, now: 10.02) == .startNow)
    #expect(
      gate.decision(isManual: false, isResumingLiveSession: true, now: 10.02) == .startNow)

    // Settling after a flick or scroll returns immediately to `.startNow`.
    gate.didSettle()
    #expect(
      gate.decision(isManual: false, isResumingLiveSession: false, now: 10.03) == .startNow)

    // Slow reading drag (<= 600 pt/s) uses a single 150 ms dwell.
    gate.scrollPhaseChanged(to: .interacting, now: 11.0)
    gate.didScroll(offsetY: 200, now: 11.0)
    gate.didScroll(offsetY: 210, now: 11.05)  // 200 pt/s
    #expect(
      gate.decision(isManual: false, isResumingLiveSession: false, now: 11.05)
        == .dwell(InlinePlaybackScrollGate.slowScrollDwell))
    gate.scrollPhaseChanged(to: .idle, now: 11.1)
    #expect(
      gate.decision(isManual: false, isResumingLiveSession: false, now: 11.1) == .startNow)
  }

  @Test func coordinatorNotifiesOnlyOutgoingAndIncomingTilesAndSuspendsWithoutTeardown() {
    @MainActor final class Harness {
      var now: TimeInterval = 100
      var viewport = CGRect(x: 0, y: 0, width: 390, height: 800)
      var selectedCallbacks: [UUID: [Bool]] = [:]
      var suspendedCallbacks: [UUID: [Bool]] = [:]
      var offscreenCount: [UUID: Int] = [:]
    }
    let harness = Harness()
    let coordinator = TimelineInlinePlaybackCoordinator(clock: { harness.now })
    let pool = InlinePlaybackPool()
    coordinator.pool = pool
    coordinator.viewportProvider = { harness.viewport }

    let idA = UUID()
    let idB = UUID()
    let idC = UUID()
    harness.selectedCallbacks = [idA: [], idB: [], idC: []]
    harness.suspendedCallbacks = [idA: [], idB: [], idC: []]
    harness.offscreenCount = [idA: 0, idB: 0, idC: 0]

    func registerTile(_ id: UUID, y: CGFloat) {
      coordinator.register(
        TimelineInlinePlaybackCoordinator.TileRecord(
          id: id,
          itemID: nil,
          allowsAutoplay: true,
          isCarouselCurrent: true,
          isManual: false,
          manualSequence: 0,
          isPaused: false,
          frameProvider: { (CGRect(x: 16, y: y, width: 358, height: 180), nil) },
          hasLiveSession: { false },
          applyVisibility: { _ in },
          applySelected: { harness.selectedCallbacks[id, default: []].append($0) },
          applySuspended: { harness.suspendedCallbacks[id, default: []].append($0) },
          applyOffscreen: { harness.offscreenCount[id, default: 0] += 1 },
          clearManualState: {}))
    }

    registerTile(idA, y: 310)  // centered at 400
    registerTile(idB, y: 520)  // lower
    registerTile(idC, y: 40)  // upper sibling
    coordinator.evaluateNow(forceImmediate: true)
    #expect(pool.selected == idA)
    #expect(harness.selectedCallbacks[idA] == [true])
    #expect(harness.selectedCallbacks[idB] == [])
    #expect(harness.selectedCallbacks[idC] == [])

    // Shift viewport so B is centered while C remains visible: ONLY A and B receive selection updates.
    harness.viewport = CGRect(x: 0, y: 200, width: 390, height: 800)  // centerY = 600
    coordinator.evaluateNow(forceImmediate: true)
    #expect(pool.selected == idB)
    #expect(harness.selectedCallbacks[idA] == [true, false])
    #expect(harness.selectedCallbacks[idB] == [true])
    #expect(harness.selectedCallbacks[idC] == [])

    // Temporary overlay cover suspends without tearing down tiles.
    coordinator.setPageVisibility(visible: true, playbackSuspended: true)
    #expect(harness.suspendedCallbacks[idB] == [true])
    #expect(harness.offscreenCount[idB] == 0)

    // Unsuspending resumes without offscreen teardown.
    coordinator.setPageVisibility(visible: true, playbackSuspended: false)
    #expect(harness.suspendedCallbacks[idB] == [true, false])
    #expect(harness.offscreenCount[idB] == 0)

    // Hiding the page stops all tiles and clears pool ownership.
    coordinator.setPageVisibility(visible: false, playbackSuspended: false)
    #expect(pool.selected == nil)
    #expect(harness.offscreenCount[idB] == 1)
    harness.now += 1
  }

}
