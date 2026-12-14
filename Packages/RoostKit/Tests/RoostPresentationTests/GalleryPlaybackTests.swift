import AVFoundation
import Foundation
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostProtocol
import SwiftUI
import Testing

@testable import RoostUI

@MainActor private final class GalleryAudioGate {
  let first = AudioLeaseDouble()
  let replacement = AudioLeaseDouble()
  let events = AsyncStream<Void>.makeStream()
  private var continuation: CheckedContinuation<Void, Never>?
  private var requests = 0
  func acquire() async -> any GalleryAudioLease {
    requests += 1
    guard requests == 1 else { return replacement }
    await withCheckedContinuation {
      continuation = $0
      events.continuation.yield(())
    }
    return first
  }
  func release() {
    continuation?.resume()
    continuation = nil
  }
}

/// Offline state-machine evidence only; these tests do not claim system PiP execution.
@MainActor private final class AudioCalls {
  var activations = 0
  var deactivations = 0
  var fail = true
}

@MainActor struct GalleryPlaybackTests {
  let owner = AccountRef(id: AccountID(userID: "gallery-reader"), sessionGeneration: 1)
  private func media(_ kind: MediaKind = .video, url: String = "https://example.test/video.mp4")
    throws -> Media
  { try playbackMedia(kind, id: "gallery", url: url) }
  @Test func galleryReadinessBufferingAndBackgroundPauseKeepTheSameSession() async throws {
    let session = PlaybackSessionDouble(reportsPause: true)
    let model = GalleryPlaybackModel(
      makeSession: { _ in session }, acquireAudio: { AudioLeaseDouble() }, supportsPiP: { true })
    let item = try media()
    await model.start(media: item, owner: owner, images: ImageAccessDouble())
    let token = model.generation
    #expect(model.phase == .preparing)
    model.readyForDisplay(true, generation: token)
    #expect(model.phase == .playing)
    session.onControl?(.waiting)
    #expect(model.phase == .buffering)
    await model.start(media: item, owner: owner, images: ImageAccessDouble())
    #expect(model.generation == token && session.played == 1)
    model.sceneChanged(.background)
    #expect(model.phase == .paused)
    model.sceneChanged(.active)
    #expect(model.phase == .paused && session.played == 1)
    let oldControl = session.onControl
    model.stop()
    oldControl?(.playing)
    model.readyForDisplay(true, generation: token)
    #expect(model.phase == .idle && !model.firstFrameReady)
  }

  @Test func pipTransitionsPreserveUntilTerminalAndForegroundDoesNotResume() async throws {
    let session = PlaybackSessionDouble(reportsPause: true)
    let lease = AudioLeaseDouble()
    let model = GalleryPlaybackModel(
      makeSession: { _ in session }, acquireAudio: { lease }, supportsPiP: { true })
    await model.start(media: try media(), owner: owner, images: ImageAccessDouble())
    let token = model.generation
    #expect(model.allowsPictureInPicture)
    #expect(!model.restore(token, attached: true))
    model.sceneChanged(.inactive)
    #expect(session.paused == 0)
    model.sceneChanged(.active)
    model.onPipWillStart(token)
    #expect(model.restore(token, attached: true))
    #expect(!model.restore(token, attached: false))
    model.sceneChanged(.inactive)
    model.sceneChanged(.background)
    #expect(session.paused == 0)
    model.onPipDidStart(token)
    #expect(model.pipState == .active)
    model.onPipWillStop(token)
    model.sceneChanged(.background)
    #expect(session.paused == 0)
    model.onPipDidStop(token)
    #expect(session.paused == 1)
    #expect(!model.restore(token, attached: true))
    model.sceneChanged(.active)
    #expect(session.played == 1)
    model.stop()
    model.stop()
    #expect(lease.releases == 1)
    #expect(session.stopped == 1)
    #expect(!model.restore(token, attached: true))
  }
  @Test func failureAndCloseRejectLateCallbacksAndReleaseResources() async throws {
    let session = PlaybackSessionDouble(reportsPause: true)
    let lease = AudioLeaseDouble()
    let model = GalleryPlaybackModel(
      makeSession: { _ in session }, acquireAudio: { lease }, supportsPiP: { true })
    await model.start(media: try media(), owner: owner, images: ImageAccessDouble())
    let token = model.generation
    let lateFailure = session.onFailure
    model.onPipWillStart(token)
    model.sceneChanged(.background)
    model.onPipFailed(token)
    #expect(session.paused == 1)
    #expect(model.pipState == .idle)
    lateFailure?()
    #expect(model.phase == .failed)
    #expect(lease.releases == 1)
    #expect(session.stopped == 1)
    model.onPipDidStart(token)
    model.onPipWillStop(token)
    model.onPipDidStop(token)
    #expect(model.pipState == .idle)
    #expect(model.phase == .failed)
    #expect(model.player == nil)
  }
  @Test func gifUnsupportedAndFailedAudioNeverAdvertisePiP() async throws {
    var acquired = 0
    let gif = PlaybackSessionDouble(reportsPause: true)
    let model = GalleryPlaybackModel(
      makeSession: { _ in gif },
      acquireAudio: {
        acquired += 1
        throw ImageLoadError.unavailable
      }, supportsPiP: { true })
    await model.start(media: try media(.animatedGIF), owner: owner, images: ImageAccessDouble())
    #expect(acquired == 0)
    #expect(!model.allowsPictureInPicture)
    model.onPipWillStart(model.generation)
    #expect(model.pipState == .idle)
    model.sceneChanged(.inactive)
    #expect(gif.paused == 1)
    await model.start(media: try media(), owner: owner, images: ImageAccessDouble())
    #expect(acquired == 1)
    #expect(model.phase == .paused)
    #expect(!model.allowsPictureInPicture)
    model.stop()
    let lease = AudioLeaseDouble()
    let unsupported = GalleryPlaybackModel(
      makeSession: { _ in PlaybackSessionDouble(reportsPause: true) }, acquireAudio: { lease },
      supportsPiP: { false }
    )
    await unsupported.start(media: try media(), owner: owner, images: ImageAccessDouble())
    #expect(!unsupported.allowsPictureInPicture)
    unsupported.stop()
    #expect(lease.releases == 1)
  }
  @Test(.timeLimit(.minutes(1))) func closeAndCancellationDuringAccessCannotCreateSession()
    async throws
  {
    for cancel in [false, true] {
      let access = ImageAccessDouble()
      await access.hold()
      var events = await access.stream().makeAsyncIterator()
      var created = 0
      let model = GalleryPlaybackModel(makeSession: { _ in
        created += 1
        return PlaybackSessionDouble(reportsPause: true)
      })
      let item = try media()
      let task = Task { await model.start(media: item, owner: owner, images: access) }
      _ = await events.next()
      if cancel { task.cancel() } else { model.stop() }
      await access.release()
      await task.value
      #expect(created == 0)
      #expect(model.phase == .idle)
    }
  }
  @Test func invalidAccessAndUnsafeURLReleaseWithoutCreatingSession() async throws {
    var created = 0
    let model = GalleryPlaybackModel(makeSession: { _ in
      created += 1
      return PlaybackSessionDouble(reportsPause: true)
    })
    let access = ImageAccessDouble()
    await access.reject()
    await model.start(media: try media(), owner: owner, images: access)
    #expect(model.phase == .failed)
    await model.start(
      media: try media(url: "http://example.test/video.mp4"), owner: owner,
      images: ImageAccessDouble())
    #expect(model.phase == .failed)
    #expect(created == 0)
  }
  @Test func oldSurfaceCannotStopNewSession() async throws {
    let first = PlaybackSessionDouble(reportsPause: true)
    let second = PlaybackSessionDouble(reportsPause: true)
    var created = 0
    let model = GalleryPlaybackModel(
      makeSession: { _ in
        created += 1
        return created == 1 ? first : second
      }, acquireAudio: { AudioLeaseDouble() }, supportsPiP: { true })
    await model.start(media: try media(), owner: owner, images: ImageAccessDouble())
    let old = model.generation
    let oldFailure = first.onFailure
    await model.start(
      media: try media(), owner: AccountRef(id: owner.id, sessionGeneration: 2),
      images: ImageAccessDouble())
    oldFailure?()
    model.stop(ifGeneration: old)
    model.onPipWillStart(old)
    #expect(first.stopped == 1)
    #expect(second.stopped == 0)
    #expect(model.phase == .preparing)
    #expect(model.pipState == .idle)
    model.stop()
  }
  @Test func reappearingSameInputKeepsSessionButChangedMediaReplacesIt() async throws {
    let first = PlaybackSessionDouble(reportsPause: true)
    let next = PlaybackSessionDouble(reportsPause: true)
    let lease = AudioLeaseDouble()
    var created = 0
    let model = GalleryPlaybackModel(
      makeSession: { _ in
        created += 1
        return created == 1 ? first : next
      }, acquireAudio: { lease }, supportsPiP: { true })
    let item = try media()
    await model.start(media: item, owner: owner, images: ImageAccessDouble())
    let token = model.generation
    model.sceneChanged(.background)
    await model.start(media: item, owner: owner, images: ImageAccessDouble())
    #expect(model.generation == token)
    #expect(created == 1 && first.played == 1 && first.stopped == 0)
    #expect(lease.releases == 0)
    await model.start(
      media: try media(.animatedGIF), owner: owner, images: ImageAccessDouble())
    #expect(model.generation != token)
    #expect(created == 2 && first.stopped == 1 && lease.releases == 1)
    #expect(next.played == 0 && next.paused == 1)
    model.stop()
  }
  @Test func galleryClaimReleasesInlineAndPoolReplacementReleasesGalleryAudio() async throws {
    let pool = InlinePlaybackPool()
    let inlineSession = PlaybackSessionDouble(reportsPause: true)
    let inline = InlinePlaybackModel(makeSession: { _ in inlineSession })
    await inline.start(
      media: try media(), owner: owner, images: ImageAccessDouble(), pool: pool,
      environment: MediaEnvironment(isExpensive: false, isConstrained: false, isLowPower: false))
    let gallerySession = PlaybackSessionDouble(reportsPause: true)
    let lease = AudioLeaseDouble()
    let model = GalleryPlaybackModel(
      makeSession: { _ in gallerySession }, acquireAudio: { lease }, supportsPiP: { true })
    await model.start(media: try media(), owner: owner, images: ImageAccessDouble(), pool: pool)
    #expect(inlineSession.stopped == 1)
    #expect(inline.phase == .idle)
    pool.claim(UUID()) {}
    #expect(gallerySession.stopped == 1)
    #expect(lease.releases == 1)
    #expect(model.phase == .idle)
  }
  @Test func sharedAudioLedgerReleasesOnlyAfterLastSceneAndRetriesActivationFailure() async throws {
    let calls = AudioCalls()
    var audio = GalleryAudioLeaseLedger()
    let activate = {
      calls.activations += 1
      if calls.fail { throw ImageLoadError.unavailable }
    }
    let deactivate = { calls.deactivations += 1 }
    #expect(throws: ImageLoadError.self) { try audio.acquire(activate: activate) }
    #expect(calls.deactivations == 0)
    calls.fail = false
    let first = try audio.acquire(activate: activate)
    let second = try audio.acquire(activate: activate)
    #expect(calls.activations == 2)
    audio.release(first, deactivate: deactivate)
    audio.release(first, deactivate: deactivate)
    #expect(calls.deactivations == 0)
    audio.release(second, deactivate: deactivate)
    audio.release(second, deactivate: deactivate)
    #expect(calls.deactivations == 1)
    let third = try audio.acquire(activate: activate)
    #expect(calls.activations == 3)
    audio.release(third, deactivate: deactivate)
    #expect(calls.deactivations == 2)
  }
  @Test func gallerySessionHoldsNativeItemForReplayWhileInlineStillAdvances() throws {
    let item = try media()
    let plan = try #require(
      VideoPlanner.playback(item.variants.map { VideoCandidate(variant: $0) }, kind: item.kind))
    let gallery = MediaPlayerSession(plan, holdsAtEnd: true)
    let inline = MediaPlayerSession(plan)
    let player = try #require(gallery.player)
    #expect(player.actionAtItemEnd == .pause)
    #expect(player.currentItem != nil)
    #expect(inline.player?.actionAtItemEnd == .advance)
    // This verifies queue configuration, not real playback to the end; the App test uses a local clip.
    gallery.pause()
    #expect(player.currentItem != nil)
    gallery.stop()
    inline.stop()
    #expect(player.currentItem == nil)
  }

  @Test func inactiveVideoWaitsForSystemPiPAndOrdinaryBackgroundPauses() async throws {
    let session = PlaybackSessionDouble(reportsPause: true)
    let model = GalleryPlaybackModel(
      makeSession: { _ in session }, acquireAudio: { AudioLeaseDouble() }, supportsPiP: { true })
    await model.start(media: try media(), owner: owner, images: ImageAccessDouble())
    model.sceneChanged(.inactive)
    #expect(session.paused == 0)
    model.onPipWillStart(model.generation)
    model.sceneChanged(.background)
    #expect(session.paused == 0)
    model.onPipFailed(model.generation)
    #expect(session.paused == 1)
    model.sceneChanged(.active)
    model.sceneChanged(.inactive)
    #expect(session.paused == 1)
    model.sceneChanged(.background)
    #expect(session.paused == 2)
    model.stop()
  }

  @Test(.timeLimit(.minutes(1))) func restorationWaitsForActiveEvenAfterPiPStops() async throws {
    for stopFirst in [false, true] {
      let model = GalleryPlaybackModel(
        makeSession: { _ in PlaybackSessionDouble(reportsPause: true) },
        acquireAudio: { AudioLeaseDouble() },
        supportsPiP: { true })
      await model.start(media: try media(), owner: owner, images: ImageAccessDouble())
      let token = model.generation
      model.onPipWillStart(token)
      model.onPipDidStart(token)
      model.sceneChanged(.background)
      let events = AsyncStream<Void>.makeStream()
      var iterator = events.stream.makeAsyncIterator()
      let task = Task {
        await model.restoreWhenReady(
          token,
          attached: {
            events.continuation.yield(())
            return true
          })
      }
      _ = await iterator.next()
      if stopFirst { model.onPipDidStop(token) }
      model.sceneChanged(.active)
      #expect(await task.value)
      model.stop()
    }
  }
  @Test(.timeLimit(.minutes(1)))
  func restorationRejectsCloseReplacementCancellationAndDetachedTimeout() async throws {
    for action in 0..<4 {
      let model = GalleryPlaybackModel(
        makeSession: { _ in PlaybackSessionDouble(reportsPause: true) },
        acquireAudio: { AudioLeaseDouble() },
        supportsPiP: { true })
      await model.start(media: try media(), owner: owner, images: ImageAccessDouble())
      let token = model.generation
      #expect(!model.restore(token, attached: true))
      #expect(await !model.restoreWhenReady(token, attached: { true }))
      model.onPipWillStart(token)
      model.onPipDidStart(token)
      model.sceneChanged(.background)
      let events = AsyncStream<Void>.makeStream()
      var iterator = events.stream.makeAsyncIterator()
      let task = Task {
        await model.restoreWhenReady(
          token,
          attached: {
            events.continuation.yield(())
            return false
          }, timeout: .milliseconds(80))
      }
      _ = await iterator.next()
      switch action {
      case 0: model.stop()
      case 1:
        await model.start(
          media: try media(),
          owner: AccountRef(id: AccountID(userID: "replacement"), sessionGeneration: 2),
          images: ImageAccessDouble())
        model.sceneChanged(.active)
      case 2: task.cancel()
      default: model.sceneChanged(.active)
      }
      #expect(await !task.value)
      model.stop()
    }
  }

  @Test(.timeLimit(.minutes(1))) func audioActivationWaitCannotResurrectClosedOrReplacedGallery()
    async throws
  {
    for replace in [false, true] {
      let audio = GalleryAudioGate()
      var created = 0
      let model = GalleryPlaybackModel(
        makeSession: { _ in
          created += 1
          return PlaybackSessionDouble(reportsPause: true)
        }, acquireAudio: { await audio.acquire() }, supportsPiP: { true })
      let item = try media()
      var events = audio.events.stream.makeAsyncIterator()
      let first = Task {
        await model.start(media: item, owner: owner, images: ImageAccessDouble())
      }
      _ = await events.next()
      if replace {
        await model.start(
          media: item, owner: AccountRef(id: AccountID(userID: "new-owner"), sessionGeneration: 2),
          images: ImageAccessDouble())
      } else {
        model.stop()
      }
      audio.release()
      await first.value
      #expect(audio.first.releases == 1)
      #expect(created == (replace ? 1 : 0))
      #expect(model.phase == (replace ? .preparing : .idle))
      #expect(audio.replacement.releases == 0)
      model.stop()
      #expect(audio.replacement.releases == (replace ? 1 : 0))
    }
  }
  @Test(.timeLimit(.minutes(1))) func cancellationDuringAudioActivationReleasesLateLease()
    async throws
  {
    let audio = GalleryAudioGate()
    var created = 0
    let model = GalleryPlaybackModel(
      makeSession: { _ in
        created += 1
        return PlaybackSessionDouble(reportsPause: true)
      }, acquireAudio: { await audio.acquire() })
    var events = audio.events.stream.makeAsyncIterator()
    let item = try media()
    let task = Task { await model.start(media: item, owner: owner, images: ImageAccessDouble()) }
    _ = await events.next()
    task.cancel()
    audio.release()
    await task.value
    #expect(audio.first.releases == 1)
    #expect(created == 0)
    #expect(model.phase == .idle)
  }

  @Test func naturalEndEventsAreUniqueAndOldPlayersAndGIFsCannotCloseTheCurrentGallery()
    async throws
  {
    let first = PlaybackSessionDouble(reportsPause: true)
    let second = PlaybackSessionDouble(reportsPause: true)
    var created = 0
    let model = GalleryPlaybackModel(makeSession: { _ in
      created += 1
      return created == 1 ? first : second
    })
    await model.start(media: try media(), owner: owner, images: ImageAccessDouble())
    first.onEnd?()
    let event = try #require(model.endEvent)
    first.onEnd?()
    #expect(model.endEvent != event)
    let late = first.onEnd
    await model.start(media: try media(.animatedGIF), owner: owner, images: ImageAccessDouble())
    #expect(model.endEvent == nil)
    late?()
    second.onEnd?()
    #expect(model.endEvent == nil)
    model.stop()
  }

  @Test(.timeLimit(.minutes(1)))
  func cancelledStartTailDoesNotStopLiveSessionKeptByReplacementStart() async throws {
    let first = PlaybackSessionDouble(reportsPause: true)
    let seekEntered = AsyncStream<Void>.makeStream()
    var seekContinuation: CheckedContinuation<Void, Never>?
    first.onSeek = { _ in
      seekEntered.continuation.yield(())
      await withCheckedContinuation { seekContinuation = $0 }
    }
    let model = GalleryPlaybackModel(
      makeSession: { _ in first }, acquireAudio: { AudioLeaseDouble() })
    let item = try media()
    let scope = MediaPlaybackResumeScope(owner: owner)
    scope.activate()
    let query = QueryIdentity(account: owner.id, timeline: .home)
    let placement = MediaPlaybackPlacement(
      entry: EntryIdentity(query: query, entryID: "e-1"), child: "c-1",
      post: PostIdentity(postID: "p-1"))
    let context = scope.context(placement)
    _ = context.position(media: item, owner: owner)
    context.save(.init(seconds: 0.5, paused: false), media: item, owner: owner)

    var entered = seekEntered.stream.makeAsyncIterator()
    let initial = Task {
      await model.start(
        media: item, owner: owner, images: ImageAccessDouble(), context: context)
    }
    _ = await entered.next()
    // A second start for the same live session chooses to keep it, while the first task cancels.
    let replacement = Task {
      await model.start(
        media: item, owner: owner, images: ImageAccessDouble(), context: context)
    }
    await replacement.value
    initial.cancel()
    seekContinuation?.resume()
    await initial.value

    #expect(first.stopped == 0)
    #expect(model.phase != .idle)
    model.stop()
  }

}
