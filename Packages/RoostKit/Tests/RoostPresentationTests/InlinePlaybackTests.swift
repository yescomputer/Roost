import AVFoundation
import Foundation
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostProtocol
import Testing

@testable import RoostUI

@MainActor private final class PlaybackFixture: InlinePlaybackSession {
  var player: AVPlayer? { nil }
  var onEnd: (@MainActor @Sendable () -> Void)?
  var onFailure: (@MainActor @Sendable () -> Void)?
  var onControl: (@MainActor @Sendable (PlaybackControl) -> Void)?
  var played = 0
  var stopped = 0
  var updated: [PlaybackPlan] = []
  func update(_ plan: PlaybackPlan) { updated.append(plan) }
  func play() {
    played += 1
    onControl?(.playing)
  }
  func stop() {
    stopped += 1
    onEnd = nil
    onFailure = nil
    onControl = nil
  }
}
private actor PlaybackAccess: ImageLoading {
  private var pending: CheckedContinuation<Void, Never>?
  private let events = AsyncStream<Void>.makeStream(bufferingPolicy: .unbounded)
  private var held = false
  private var rejected = false
  func hold() { held = true }
  func reject() { rejected = true }
  func stream() -> AsyncStream<Void> { events.stream }
  func release() {
    pending?.resume()
    pending = nil
  }
  func validateAccess(_ access: ImageAccess) async throws {
    if held {
      await withCheckedContinuation {
        pending = $0
        events.continuation.yield(())
      }
    }
    if rejected { throw ImageLoadError.unavailable }
  }
  func preview(_ request: ImageRequest) -> LoadedImage? { nil }
  func load(_ request: ImageRequest) throws -> LoadedImage { throw ImageLoadError.unavailable }
}

@MainActor struct InlinePlaybackTests {
  private let owner = AccountRef(id: AccountID(userID: "reader"), sessionGeneration: 1)
  private let environment = MediaEnvironment(
    isExpensive: false, isConstrained: false, isLowPower: false)
  private func media(_ kind: MediaKind = .video, url: String = "https://example.test/video.mp4")
    throws -> Media
  {
    Media(
      id: .remote("media"), kind: kind, previewURL: nil, alt: nil, width: 320, height: 180,
      durationMilliseconds: 1_000,
      variants: [
        MediaVariant(url: try #require(URL(string: url)), contentType: "video/mp4", bitrate: nil)
      ])
  }
  @Test func firstFrameAndControlCallbacksBelongToTheirSession() async throws {
    let first = PlaybackFixture()
    let next = PlaybackFixture()
    var sessions = [first, next]
    let model = InlinePlaybackModel { _ in sessions.removeFirst() }
    let pool = InlinePlaybackPool()
    await model.start(
      media: try media(), owner: owner, images: PlaybackAccess(), pool: pool,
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
      owner: owner, images: PlaybackAccess(), pool: pool,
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
    let session = PlaybackFixture()
    let model = InlinePlaybackModel { _ in
      created += 1
      return session
    }
    let pool = InlinePlaybackPool()
    let media = try media()
    await model.start(
      media: media, owner: owner, images: PlaybackAccess(), pool: pool,
      environment: environment, quality: .standard)
    await model.start(
      media: media, owner: owner, images: PlaybackAccess(), pool: pool,
      environment: environment, quality: .low)
    #expect(created == 1 && session.stopped == 0)
    #expect(session.updated.last?.preferredShortEdge == 360)
    let cancelled = Task {
      await model.start(
        media: media, owner: owner, images: PlaybackAccess(), pool: pool,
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
    let first = PlaybackFixture()
    let second = PlaybackFixture()
    let a = InlinePlaybackModel { _ in first }
    let b = InlinePlaybackModel { _ in second }
    await a.start(
      media: try media(), owner: owner, images: PlaybackAccess(), pool: pool,
      environment: environment)
    #expect(first.played == 1)
    await b.start(
      media: try media(), owner: owner, images: PlaybackAccess(), pool: pool,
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
    let images = PlaybackAccess()
    await images.hold()
    var events = await images.stream().makeAsyncIterator()
    let session = PlaybackFixture()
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
    let session = PlaybackFixture()
    var captured: PlaybackPlan?
    let model = InlinePlaybackModel { plan in
      captured = plan
      return session
    }
    await model.start(
      media: try media(.animatedGIF), owner: owner, images: PlaybackAccess(),
      pool: InlinePlaybackPool(), environment: environment)
    #expect(captured?.loops == true)
    #expect(captured?.startsMuted == true)
    session.onEnd?()
    #expect(session.stopped == 1)
    #expect(model.phase == .idle)
  }
  @Test func unsafeMediaAndRejectedAccountAccessNeverCreateAPlayer() async throws {
    let session = PlaybackFixture()
    let model = InlinePlaybackModel { _ in session }
    let pool = InlinePlaybackPool()
    await model.start(
      media: try media(url: "http://example.test/video.mp4"), owner: owner,
      images: PlaybackAccess(), pool: pool, environment: environment)
    #expect(model.phase == .failed)
    let denied = PlaybackAccess()
    await denied.reject()
    await model.start(
      media: try media(), owner: owner, images: denied, pool: pool, environment: environment)
    #expect(model.phase == .failed)
    #expect(session.played == 0)
  }
  @Test func itemFailureReleasesThePlayerAndLateEndDoesNotClearTheError() async throws {
    let session = PlaybackFixture()
    let model = InlinePlaybackModel { _ in session }
    let pool = InlinePlaybackPool()
    await model.start(
      media: try media(), owner: owner, images: PlaybackAccess(), pool: pool,
      environment: environment)
    let lateEnd = session.onEnd
    session.onFailure?()
    #expect(model.phase == .failed)
    #expect(model.player == nil)
    #expect(session.stopped == 1)
    lateEnd?()
    #expect(model.phase == .failed)
  }
  @Test func nominationIsStableAndManualPlaybackTakesPriorityWithoutAnAutoplayLoop() {
    let pool = InlinePlaybackPool()
    let a = UUID()
    let b = UUID()
    let c = UUID()
    pool.nominate(a, eligible: true, manual: false)
    pool.nominate(b, eligible: true, manual: false)
    pool.nominate(c, eligible: true, manual: false)
    #expect(pool.selected == a)
    pool.nominate(b, eligible: true, manual: true)
    pool.nominate(a, eligible: true, manual: false)
    #expect(pool.selected == b)
    pool.remove(b)
    #expect(pool.selected == a)
    pool.remove(a)
    #expect(pool.selected == c)
    pool.remove(c)
    #expect(pool.selected == nil)
  }

  @Test func automaticStartDwellsBeforeCreatingSessionWhileManualAndResumeStartImmediately()
    async throws
  {
    actor DwellGate {
      private var recordedDurations: [Duration] = []
      private var waiting: CheckedContinuation<Void, any Error>?
      private var enteredWaiter: CheckedContinuation<Void, Never>?
      private var hasEntered = false
      private var holdNext = false
      func hold() {
        holdNext = true
        hasEntered = false
      }
      func durations() -> [Duration] { recordedDurations }
      func waitUntilEntered() async {
        if hasEntered {
          hasEntered = false
          return
        }
        await withCheckedContinuation { enteredWaiter = $0 }
      }
      func sleep(_ duration: Duration) async throws {
        recordedDurations.append(duration)
        guard holdNext else { return }
        holdNext = false
        try await withTaskCancellationHandler {
          try await waitForRelease()
        } onCancel: {
          Task { await self.cancelWaiting() }
        }
      }
      private func waitForRelease() async throws {
        try await withCheckedThrowingContinuation {
          (continuation: CheckedContinuation<Void, any Error>) in
          if Task.isCancelled {
            continuation.resume(throwing: CancellationError())
          } else {
            waiting = continuation
            if let waiter = enteredWaiter {
              enteredWaiter = nil
              waiter.resume()
            } else {
              hasEntered = true
            }
          }
        }
      }
      func finish() {
        waiting?.resume()
        waiting = nil
      }
      private func cancelWaiting() {
        waiting?.resume(throwing: CancellationError())
        waiting = nil
      }
    }

    var created = 0
    let sessions = [PlaybackFixture(), PlaybackFixture()]
    var nextIndex = 0
    let model = InlinePlaybackModel { _ in
      created += 1
      let session = sessions[nextIndex]
      nextIndex += 1
      return session
    }
    let pool = InlinePlaybackPool()
    let item = try media()
    let gate = DwellGate()

    // Leaving during the automatic dwell cancels before any session is created.
    await gate.hold()
    let cancelled = Task {
      await model.startAfterDwellIfNeeded(
        media: item, owner: owner, images: PlaybackAccess(), pool: pool,
        environment: environment, manual: false, sleep: { try await gate.sleep($0) })
    }
    await gate.waitUntilEntered()
    cancelled.cancel()
    await cancelled.value
    #expect(created == 0)
    #expect(model.phase == .idle)
    #expect(await gate.durations() == [InlinePlaybackModel.automaticStartDwell])

    // Completing the automatic dwell creates and starts the session.
    await gate.hold()
    let automatic = Task {
      await model.startAfterDwellIfNeeded(
        media: item, owner: owner, images: PlaybackAccess(), pool: pool,
        environment: environment, manual: false, sleep: { try await gate.sleep($0) })
    }
    await gate.waitUntilEntered()
    #expect(created == 0)
    await gate.finish()
    await automatic.value
    #expect(created == 1)
    #expect(sessions[0].played == 1)
    #expect(
      await gate.durations() == [
        InlinePlaybackModel.automaticStartDwell, InlinePlaybackModel.automaticStartDwell,
      ])

    // Resuming an already-presented automatic session skips the dwell.
    model.suspend()
    await model.startAfterDwellIfNeeded(
      media: item, owner: owner, images: PlaybackAccess(), pool: pool,
      environment: environment, manual: false, sleep: { try await gate.sleep($0) })
    #expect(created == 1)
    #expect(sessions[0].played == 2)
    #expect(await gate.durations().count == 2)

    // Manual start bypasses the dwell and creates a session immediately.
    model.stop()
    await model.startAfterDwellIfNeeded(
      media: item, owner: owner, images: PlaybackAccess(), pool: pool,
      environment: environment, manual: true, sleep: { try await gate.sleep($0) })
    #expect(created == 2)
    #expect(sessions[1].played == 1)
    #expect(await gate.durations().count == 2)
    model.stop()
  }

}
