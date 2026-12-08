import AVFoundation
import Foundation
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostProtocol
import Testing

@testable import RoostUI

@MainActor private final class ResumeSeekGate {
  let events = AsyncStream<Double>.makeStream()
  private var continuation: CheckedContinuation<Void, Never>?
  func wait(_ seconds: Double) async {
    await withCheckedContinuation {
      continuation = $0
      events.continuation.yield(seconds)
    }
  }
  func finish() {
    continuation?.resume()
    continuation = nil
  }
}

@MainActor private final class ResumeSession: InlinePlaybackSession {
  var player: AVPlayer? { nil }
  var position: Double? = 0
  var onEnd: (@MainActor @Sendable () -> Void)?
  var onFailure: (@MainActor @Sendable () -> Void)?
  var onControl: (@MainActor @Sendable (PlaybackControl) -> Void)?
  var plays = 0
  var pauses = 0
  var stops = 0
  var seeks: [Double] = []
  private let seekGate: ResumeSeekGate?
  init(seekGate: ResumeSeekGate? = nil) { self.seekGate = seekGate }
  func play() {
    plays += 1
    onControl?(.playing)
  }
  func pause() {
    pauses += 1
    onControl?(.paused)
  }
  func seek(to seconds: Double) async {
    seeks.append(seconds)
    await seekGate?.wait(seconds)
    position = seconds
  }
  func stop() {
    stops += 1
    onEnd = nil
    onFailure = nil
    onControl = nil
  }
}
private actor ResumeAccess: ImageLoading {
  func validateAccess(_ access: ImageAccess) {}
  func preview(_ request: ImageRequest) -> LoadedImage? { nil }
  func load(_ request: ImageRequest) throws -> LoadedImage { throw ImageLoadError.unavailable }
}
private actor ResumeAuthorizationGate: ImageLoading {
  private let events = AsyncStream<Void>.makeStream()
  private var continuation: CheckedContinuation<Void, Never>?
  func started() -> AsyncStream<Void> { events.stream }
  func validateAccess(_ access: ImageAccess) async {
    await withCheckedContinuation {
      continuation = $0
      events.continuation.yield(())
    }
  }
  func finish() {
    continuation?.resume()
    continuation = nil
  }
  func preview(_ request: ImageRequest) -> LoadedImage? { nil }
  func load(_ request: ImageRequest) throws -> LoadedImage { throw ImageLoadError.unavailable }
}
@MainActor private final class ResumeAudio: GalleryAudioLease {
  func release() {}
}

@MainActor struct MediaPlaybackResumeTests {
  private let owner = AccountRef(id: AccountID(userID: "resume-reader"), sessionGeneration: 1)
  private let environment = MediaEnvironment(
    isExpensive: false, isConstrained: false, isLowPower: false)
  private func media(url: String = "https://video.twimg.com/fixture.mp4") -> Media {
    Media(
      id: .remote("clip"), kind: .video, previewURL: nil, alt: nil, width: 640, height: 360,
      durationMilliseconds: 60_000,
      variants: [MediaVariant(url: URL(string: url)!, contentType: "video/mp4", bitrate: nil)])
  }
  private func placement(_ child: String = "original") -> MediaPlaybackPlacement {
    MediaPlaybackPlacement(
      entry: EntryIdentity(
        query: QueryIdentity(account: owner.id, timeline: .home), entryID: "entry"),
      child: child, post: PostIdentity(postID: "post"))
  }

  @Test func pauseAndManualResumeKeepTheSameAutoplaySessionFrameAndPosition() async {
    let scope = MediaPlaybackResumeScope(owner: owner)
    let context = scope.context(placement())
    let session = ResumeSession()
    var creations = 0
    let model = InlinePlaybackModel { _ in
      creations += 1
      return session
    }
    let pool = InlinePlaybackPool()
    await model.start(
      media: media(), owner: owner, images: ResumeAccess(), pool: pool,
      environment: environment, manual: false, context: context)
    model.readyForDisplay(true, generation: model.generation)
    session.position = 12
    let token = model.generation
    model.pause()
    #expect(model.phase == .paused && model.firstFrameReady)
    #expect(session.stops == 0 && session.pauses == 1)
    await model.start(
      media: media(), owner: owner, images: ResumeAccess(), pool: pool,
      environment: environment, manual: true, context: context)
    #expect(creations == 1 && model.generation == token && session.position == 12)
    #expect(model.phase == .playing && session.plays == 2)
    model.stop()
  }

  @Test func inlineGalleryAndInlineShareOnlyTheirAppearanceAndPreserveNativePause() async {
    let scope = MediaPlaybackResumeScope(owner: owner)
    let context = scope.context(placement())
    let inlineSession = ResumeSession()
    var initialPlan: PlaybackPlan?
    let inline = InlinePlaybackModel { plan in
      initialPlan = plan
      return inlineSession
    }
    let pool = InlinePlaybackPool()
    await inline.start(
      media: media(), owner: owner, images: ResumeAccess(), pool: pool,
      environment: environment, manual: true, context: context)
    #expect(initialPlan?.startsMuted == false)
    inlineSession.position = 12
    let gallerySession = ResumeSession()
    let gallery = GalleryPlaybackModel(
      makeSession: { _ in gallerySession }, acquireAudio: { ResumeAudio() }, supportsPiP: { false })
    await gallery.start(
      media: media(), owner: owner, images: ResumeAccess(), pool: pool, context: context)
    #expect(inlineSession.stops == 1 && gallerySession.seeks == [12])
    gallerySession.position = 24
    gallerySession.pause()
    gallery.stop()
    let returnedSession = ResumeSession()
    var returnedPlan: PlaybackPlan?
    let returned = InlinePlaybackModel { plan in
      returnedPlan = plan
      return returnedSession
    }
    await returned.start(
      media: media(), owner: owner, images: ResumeAccess(), pool: pool,
      environment: environment, manual: false, context: context)
    #expect(returnedSession.seeks == [24])
    #expect(returnedPlan?.startsMuted == true)
    #expect(returnedSession.plays == 0 && returned.phase == .paused)
    await returned.start(
      media: media(), owner: owner, images: ResumeAccess(), pool: pool,
      environment: environment, manual: true, context: context)
    #expect(returnedSession.plays == 1 && returnedSession.seeks == [24])
    returned.stop()
  }

  @Test(.timeLimit(.minutes(1)), arguments: [false, true])
  func inlineStopDuringSeekPreservesTheTargetAndLateCompletionCannotClearANewSeek(paused: Bool)
    async throws
  {
    let scope = MediaPlaybackResumeScope(owner: owner)
    let context = scope.context(placement())
    let item = media()
    let expected = MediaPlaybackPosition(seconds: 24, paused: paused)
    _ = context.position(media: item, owner: owner)
    context.save(expected, media: item, owner: owner)
    let firstGate = ResumeSeekGate()
    let secondGate = ResumeSeekGate()
    var firstEvents = firstGate.events.stream.makeAsyncIterator()
    var secondEvents = secondGate.events.stream.makeAsyncIterator()
    let first = ResumeSession(seekGate: firstGate)
    let second = ResumeSession(seekGate: secondGate)
    let final = ResumeSession()
    var sessions = [first, second, final]
    let model = InlinePlaybackModel { _ in sessions.removeFirst() }
    let pool = InlinePlaybackPool()
    defer {
      firstGate.finish()
      secondGate.finish()
      model.stop()
    }
    let firstStart = Task {
      await model.start(
        media: item, owner: owner, images: ResumeAccess(), pool: pool,
        environment: environment, manual: false, context: context)
    }
    #expect(await firstEvents.next() == 24)
    #expect(first.position == 0)
    first.onControl?(.paused)
    model.stop()
    try #require(context.position(media: item, owner: owner) == expected)
    let secondStart = Task {
      await model.start(
        media: item, owner: owner, images: ResumeAccess(), pool: pool,
        environment: environment, manual: false, context: context)
    }
    #expect(await secondEvents.next() == 24)
    second.onControl?(.paused)
    let secondGeneration = model.generation
    firstGate.finish()
    await firstStart.value
    #expect(model.generation == secondGeneration && second.position == 0)
    model.stop()
    try #require(context.position(media: item, owner: owner) == expected)
    secondGate.finish()
    await secondStart.value
    await model.start(
      media: item, owner: owner, images: ResumeAccess(), pool: pool,
      environment: environment, manual: false, context: context)
    #expect(final.seeks == [24] && final.plays == (paused ? 0 : 1))
    #expect(first.plays == 0 && second.plays == 0)
  }

  @Test(.timeLimit(.minutes(1)), arguments: [false, true])
  func pauseWhileAuthorizingKeepsTheCheckpointAndPreventsLateAutoplay(leavesBeforeCompletion: Bool)
    async throws
  {
    let scope = MediaPlaybackResumeScope(owner: owner)
    let context = scope.context(placement())
    let item = media()
    _ = context.position(media: item, owner: owner)
    context.save(.init(seconds: 24, paused: false), media: item, owner: owner)
    let expected = MediaPlaybackPosition(seconds: 24, paused: true)
    let access = ResumeAuthorizationGate()
    var events = await access.started().makeAsyncIterator()
    let first = ResumeSession()
    var creations = 0
    let model = InlinePlaybackModel { _ in
      creations += 1
      return first
    }
    let returnedSession = ResumeSession()
    let returned = InlinePlaybackModel { _ in returnedSession }
    let pool = InlinePlaybackPool()
    defer {
      model.stop()
      returned.stop()
    }
    let start = Task {
      await model.start(
        media: item, owner: owner, images: access, pool: pool,
        environment: environment, manual: true, context: context)
    }
    _ = await events.next()
    model.pause()
    #expect(model.phase == .paused && creations == 0)
    #expect(context.position(media: item, owner: owner) == expected)
    if leavesBeforeCompletion {
      model.stop()
      await returned.start(
        media: item, owner: owner, images: ResumeAccess(), pool: pool,
        environment: environment, manual: false, context: context)
    }
    await access.finish()
    await start.value
    if leavesBeforeCompletion {
      #expect(creations == 0 && model.phase == .idle)
      #expect(returnedSession.seeks == [24] && returnedSession.plays == 0)
      #expect(returned.phase == .paused)
    } else {
      #expect(creations == 1 && first.seeks == [24] && first.plays == 0)
      #expect(model.phase == .paused)
    }
    #expect(context.position(media: item, owner: owner) == expected)
  }

  @Test(.timeLimit(.minutes(1)), arguments: [false, true])
  func galleryStopDuringSeekPreservesTheTargetAndLateCompletionCannotClearANewSeek(paused: Bool)
    async throws
  {
    let scope = MediaPlaybackResumeScope(owner: owner)
    let context = scope.context(placement())
    let item = media()
    let expected = MediaPlaybackPosition(seconds: 24, paused: paused)
    _ = context.position(media: item, owner: owner)
    context.save(expected, media: item, owner: owner)
    let firstGate = ResumeSeekGate()
    let secondGate = ResumeSeekGate()
    var firstEvents = firstGate.events.stream.makeAsyncIterator()
    var secondEvents = secondGate.events.stream.makeAsyncIterator()
    let first = ResumeSession(seekGate: firstGate)
    let second = ResumeSession(seekGate: secondGate)
    let final = ResumeSession()
    var sessions = [first, second, final]
    let model = GalleryPlaybackModel(
      makeSession: { _ in sessions.removeFirst() }, acquireAudio: { ResumeAudio() },
      supportsPiP: { false })
    let pool = InlinePlaybackPool()
    defer {
      firstGate.finish()
      secondGate.finish()
      model.stop()
    }
    let firstStart = Task {
      await model.start(
        media: item, owner: owner, images: ResumeAccess(), pool: pool, context: context)
    }
    #expect(await firstEvents.next() == 24)
    #expect(first.position == 0)
    first.onControl?(.paused)
    model.stop()
    try #require(context.position(media: item, owner: owner) == expected)
    let secondStart = Task {
      await model.start(
        media: item, owner: owner, images: ResumeAccess(), pool: pool, context: context)
    }
    #expect(await secondEvents.next() == 24)
    second.onControl?(.paused)
    let secondGeneration = model.generation
    firstGate.finish()
    await firstStart.value
    #expect(model.generation == secondGeneration && second.position == 0)
    model.stop()
    try #require(context.position(media: item, owner: owner) == expected)
    secondGate.finish()
    await secondStart.value
    await model.start(
      media: item, owner: owner, images: ResumeAccess(), pool: pool, context: context)
    #expect(final.seeks == [24] && final.plays == (paused ? 0 : 1))
    #expect(first.plays == 0 && second.plays == 0)
  }

  @Test func aPausedPlayerOnlyPresentsItsCurrentInputAndIgnoresAnInvalidatedPage() async {
    let scope = MediaPlaybackResumeScope(owner: owner)
    let context = scope.context(placement())
    let session = ResumeSession()
    let model = InlinePlaybackModel { _ in session }
    let pool = InlinePlaybackPool()
    await model.start(
      media: media(), owner: owner, images: ResumeAccess(), pool: pool,
      environment: environment, context: context)
    model.pause()
    #expect(model.presents(media(), owner: owner, context: context))
    #expect(
      !model.presents(
        media(url: "https://video.twimg.com/replaced.mp4"), owner: owner,
        context: context))
    #expect(!model.presents(media(), owner: owner, context: scope.context(placement("repost"))))
    #expect(
      !model.presents(
        media(), owner: AccountRef(id: owner.id, sessionGeneration: 2),
        context: context))
    let token = model.generation
    scope.invalidate()
    session.onControl?(.playing)
    model.readyForDisplay(true, generation: token)
    #expect(!model.presents(media(), owner: owner, context: context))
    #expect(model.phase == .paused && !model.firstFrameReady)
    model.stop()
    #expect(session.stops == 1)
  }

  @Test func changedMediaOwnerOccurrenceAndPageCannotBorrowOrReviveOldProgress() async {
    let scope = MediaPlaybackResumeScope(owner: owner)
    let first = scope.context(placement())
    _ = first.position(media: media(), owner: owner)
    first.save(.init(seconds: 20, paused: true), media: media(), owner: owner)
    #expect(first.position(media: media(), owner: owner)?.seconds == 20)
    #expect(scope.context(placement("repost")).position(media: media(), owner: owner) == nil)
    let other = AccountRef(id: owner.id, sessionGeneration: 2)
    #expect(first.position(media: media(), owner: other) == nil)
    let changed = media(url: "https://video.twimg.com/replaced.mp4")
    #expect(first.position(media: changed, owner: owner) == nil)
    first.save(.init(seconds: 50, paused: true), media: media(), owner: owner)
    #expect(first.position(media: changed, owner: owner) == nil)
    first.save(.init(seconds: 7, paused: true), media: changed, owner: owner)
    #expect(first.position(media: changed, owner: owner)?.seconds == 7)
    scope.invalidate()
    scope.activate()
    first.save(.init(seconds: 50, paused: true), media: changed, owner: owner)
    #expect(!first.accepts(owner))
    #expect(scope.context(placement()).position(media: changed, owner: owner) == nil)
    var created = 0
    let model = InlinePlaybackModel { _ in
      created += 1
      return ResumeSession()
    }
    await model.start(
      media: changed, owner: owner, images: ResumeAccess(), pool: InlinePlaybackPool(),
      environment: environment, context: first)
    #expect(created == 0 && model.phase == .idle)
  }

  @Test func finishedAndNonfinitePositionsDoNotSeekOutsideTheClip() {
    let scope = MediaPlaybackResumeScope(owner: owner)
    let context = scope.context(placement())
    _ = context.position(media: media(), owner: owner)
    context.save(.init(seconds: .infinity, paused: false), media: media(), owner: owner)
    #expect(context.position(media: media(), owner: owner) == nil)
    context.save(.init(seconds: 60, paused: true), media: media(), owner: owner)
    #expect(
      context.position(media: media(), owner: owner)
        == MediaPlaybackPosition(seconds: 0, paused: true))
  }

  @Test func evictedOccurrencesCannotReinsertProgressFromAnOldPlayer() {
    let scope = MediaPlaybackResumeScope(owner: owner)
    let first = scope.context(placement())
    _ = first.position(media: media(), owner: owner)
    first.save(.init(seconds: 8, paused: true), media: media(), owner: owner)
    for index in 0..<MediaPlaybackResumeScope.maximumRecords {
      _ = scope.context(placement("other-\(index)")).position(media: media(), owner: owner)
    }
    first.save(.init(seconds: 20, paused: true), media: media(), owner: owner)
    #expect(first.position(media: media(), owner: owner) == nil)
  }
}
