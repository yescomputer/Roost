import AVFoundation
import AVKit
import Foundation
import Observation
import RoostDiagnostics
import RoostDomain
import RoostIdentity
import RoostMedia
import SwiftUI

@MainActor protocol GalleryAudioLease: AnyObject {
  func release()
}

/// Synchronous accounting used inside the production actor and exercised with offline operations.
nonisolated struct GalleryAudioLeaseLedger: Sendable {
  private var holders = Set<UUID>()
  mutating func acquire(activate: () throws -> Void) throws -> UUID {
    if holders.isEmpty { try activate() }
    let id = UUID()
    holders.insert(id)
    return id
  }
  mutating func release(_ id: UUID, deactivate: () -> Void) {
    guard holders.remove(id) != nil, holders.isEmpty else { return }
    deactivate()
  }
}

/// Serial audio operations run away from the main executor. No suspension occurs inside an
/// activation/deactivation operation, so a last release cannot interleave with a new acquire.
private actor SystemGalleryAudioBackend {
  static let shared = SystemGalleryAudioBackend()
  private var ledger = GalleryAudioLeaseLedger()
  func acquire() throws -> UUID {
    try ledger.acquire {
      #if os(iOS)
        let audio = AVAudioSession.sharedInstance()
        try audio.setCategory(.playback, mode: .moviePlayback)
        try audio.setActive(true)
      #endif
    }
  }
  func release(_ id: UUID) {
    ledger.release(id) {
      #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
      #endif
    }
  }
}

@MainActor private final class SystemGalleryAudioLease: GalleryAudioLease {
  private var id: UUID?
  init(id: UUID) { self.id = id }
  func release() {
    guard let id else { return }
    self.id = nil
    Task { await SystemGalleryAudioBackend.shared.release(id) }
  }
}

@MainActor func acquireSystemGalleryAudio() async throws -> any GalleryAudioLease {
  let id = try await SystemGalleryAudioBackend.shared.acquire()
  return SystemGalleryAudioLease(id: id)
}

@MainActor @Observable final class GalleryPlaybackModel {
  enum PiPState { case idle, starting, active, stopping }
  var phase: PlaybackPhase { playback.phase }
  var firstFrameReady: Bool { playback.hasFirstFrame }
  @ObservationIgnored private let playback: PlaybackState
  private(set) var endEvent: UUID?
  private(set) var displayIsLandscape: Bool?
  @ObservationIgnored private var playbackPlan: PlaybackPlan?
  private(set) var pipState = PiPState.idle
  /// The system player's own full screen covers the gallery without leaving it, so the
  /// gallery keeps its access, saves and player while it is shown.
  private(set) var nativeFullScreen = false
  private(set) var player: AVPlayer?
  private(set) var generation = UUID()
  private(set) var allowsPictureInPicture = false
  private(set) var holdRate = VideoHoldPlaybackRateModel()
  /// The gallery is closing: the page shows the cover again over the paused player, so the
  /// zoom flies back with the picture the post shows (`beginDismissal()`).
  private(set) var dismissing = false
  var isHoldingPlaybackRate: Bool { holdRate.isActive }
  var activeHoldPlaybackRate: Float { holdRate.activeRate }
  @ObservationIgnored private var session: (any InlinePlaybackSession)?
  @ObservationIgnored private var audioLease: (any GalleryAudioLease)?
  @ObservationIgnored private var owner: AccountRef?
  @ObservationIgnored private var media: Media?
  @ObservationIgnored private var scene = ScenePhase.active
  @ObservationIgnored private var mediaKind: MediaKind?
  @ObservationIgnored private var progressOwner: AccountRef?
  private struct SavedPosition {
    let version: MediaPlaybackVersion
    let position: MediaPlaybackPosition
  }
  @ObservationIgnored private var positions: [MediaIdentity: SavedPosition] = [:]
  @ObservationIgnored private var resumeContext: MediaPlaybackContext?
  @ObservationIgnored private var pendingResume: MediaPlaybackPosition?
  @ObservationIgnored private var loadToken = UUID()
  @ObservationIgnored private weak var pool: InlinePlaybackPool?
  @ObservationIgnored private let claimID = UUID()
  #if DEBUG
    @ObservationIgnored var debugProbeSink = DebugProbeSink()

    private func makeMediaSession(plan: PlaybackPlan) -> any InlinePlaybackSession {
      MediaPlayerSession(plan, holdsAtEnd: true, playbackURL: debugProbeSink.playbackURL)
    }

    private func recordGalleryEvent(
      _ event: String, fields: @autoclosure () -> [String: String] = [:]
    ) {
      runtimeEvidence(event, fields: fields())
    }

    func runtimeEvidence(_ event: String, fields: [String: String] = [:]) {
      guard debugProbeSink.gallery != nil else { return }
      var sample = fields
      sample["event"] = event
      sample["kind"] = mediaKind.map { String(describing: $0) } ?? "none"
      sample["phase"] = String(describing: phase)
      sample["scene"] = String(describing: scene)
      sample["generation"] = generation.uuidString
      sample["rate"] = player.map { String($0.rate) } ?? "none"
      sample["time"] = player.map { String($0.currentTime().seconds) } ?? "none"
      sample["itemStatus"] = player?.currentItem.map { String($0.status.rawValue) } ?? "none"
      sample["container"] = playbackPlan?.container.rawValue ?? "none"
      sample["pipAllowed"] = String(allowsPictureInPicture)
      sample["pipState"] = String(describing: pipState)
      sample["mediaRequests"] =
        player?.currentItem?.accessLog().map {
          String($0.events.reduce(0) { $0 + max(0, $1.numberOfMediaRequests) })
        } ?? "none"
      debugProbeSink.gallery?(sample)
    }
  #else
    private func makeMediaSession(plan: PlaybackPlan) -> any InlinePlaybackSession {
      MediaPlayerSession(plan, holdsAtEnd: true)
    }

    private func recordGalleryEvent(
      _ event: String, fields: @autoclosure () -> [String: String] = [:]
    ) {}
  #endif
  @ObservationIgnored private let makeSession:
    (@MainActor (PlaybackPlan) -> any InlinePlaybackSession)?
  @ObservationIgnored private let acquireAudio: @MainActor () async throws -> any GalleryAudioLease
  @ObservationIgnored private let supportsPiP: @MainActor () -> Bool

  init(
    diagnostics: Diagnostics = Diagnostics(category: .ui),
    makeSession: (@MainActor (PlaybackPlan) -> any InlinePlaybackSession)? = nil,
    acquireAudio: @escaping @MainActor () async throws -> any GalleryAudioLease =
      acquireSystemGalleryAudio,
    supportsPiP: @escaping @MainActor () -> Bool = {
      #if os(iOS)
        AVPictureInPictureController.isPictureInPictureSupported()
      #else
        false
      #endif
    }
  ) {
    self.makeSession = makeSession
    playback = PlaybackState(diagnostics: diagnostics)
    self.acquireAudio = acquireAudio
    self.supportsPiP = supportsPiP
  }

  func start(
    media: Media, owner: AccountRef, images: any ImageLoading, pool: InlinePlaybackPool? = nil,
    quality: VideoQuality = .auto, environment: MediaEnvironment? = nil,
    context: MediaPlaybackContext? = nil
  ) async {
    guard context?.accepts(owner) != false else {
      stop()
      return
    }
    // UIKit full-screen playback can cover/reveal the SwiftUI gallery and restart its task.
    // Keep the exact live input; an owner/session-generation or media change still replaces it.
    let nextPlan = VideoPlanner.playback(
      media.variants.map { VideoCandidate(variant: $0) }, kind: media.kind,
      quality: quality, environment: environment)
    if self.media == media, self.owner == owner, phase != .idle, phase != .failed,
      let session, let current = playbackPlan, let nextPlan, current.continues(as: nextPlan),
      resumeContext == context
    {
      // A network, Low Power or quality change on the same stream adjusts the live item;
      // the player, its buffer and the audio session stay.
      if current != nextPlan {
        session.update(nextPlan)
        playbackPlan = nextPlan
      }
      // Claim load ownership so a cancelled predecessor finishing seek/track probing cannot
      // tear down the live session we chose to keep.
      loadToken = UUID()
      return
    }
    let wasPaused =
      self.media == media && self.owner == owner && phase == .paused
      && resumeContext == context
    let sameProgressScope = progressOwner == owner && resumeContext == context
    stop(keepingPositions: true)
    if !sameProgressScope {
      positions = [:]
      progressOwner = owner
    }
    playback.begin(surface: .gallery, kind: media.kind == .animatedGIF ? .animatedGIF : .video)
    self.owner = owner
    self.media = media
    resumeContext = context
    mediaKind = media.kind
    let token = generation
    let currentLoad = UUID()
    loadToken = currentLoad
    do {
      try await images.validateAccess(.account(owner))
      try Task.checkCancellation()
      guard generation == token else { return }
      guard context?.accepts(owner) != false else {
        stop()
        return
      }
      guard
        let plan = nextPlan
      else {
        stop(keepingPositions: true, outcome: .failed)
        playback.fail()
        return
      }
      if media.kind == .video {
        // Failure still permits ordinary native playback, but never advertises PiP eligibility.
        let acquired = try? await acquireAudio()
        guard generation == token, !Task.isCancelled, context?.accepts(owner) != false else {
          acquired?.release()
          if generation == token { stop(keepingPositions: true) }
          return
        }
        audioLease = acquired
        allowsPictureInPicture = acquired != nil && supportsPiP()
      }
      self.pool = pool
      pool?.claim(claimID) { [weak self] in
        self?.recordGalleryEvent("pool-replaced")
        self?.stop(keepingPositions: true)
      }
      // Claiming the gallery first makes the outgoing inline player save its final position.
      let restored: MediaPlaybackPosition?
      if let context {
        restored = context.position(media: media, owner: owner)
      } else {
        restored = positions[media.id].flatMap {
          $0.version == MediaPlaybackVersion(media) ? $0.position : nil
        }
      }
      let session = makeSession?(plan) ?? makeMediaSession(plan: plan)
      session.onFailure = { [weak self] in
        guard let self, self.generation == token else { return }
        self.stop(keepingPositions: true, outcome: .failed)
        self.playback.fail()
      }
      session.onEnd = { [weak self] in
        guard let self, self.accepts(token), self.mediaKind == .video else { return }
        self.playback.ended()
        self.endEvent = UUID()
      }
      session.onControl = { [weak self] control in
        guard let self, self.accepts(token) else { return }
        self.playback.receive(control)
      }
      session.observeAccessLog(
        surface: .gallery, kind: media.kind == .animatedGIF ? .animatedGIF : .video
      ) { [weak self] sample in
        guard let self, self.accepts(token) else { return }
        self.playback.recordAccessSample(sample)
      }
      playbackPlan = plan
      // Native controls remain available unless the owning single-video gallery closes.
      self.session = session
      player = session.player
      if let position = restored?.seconds, position > 0 {
        // A close during restoration keeps the target, not the new player's initial zero.
        pendingResume = MediaPlaybackPosition(
          seconds: position, paused: scene != .active || wasPaused || restored?.paused == true)
        await session.seek(to: position)
        guard generation == token, loadToken == currentLoad else { return }
        if Task.isCancelled {
          if !nativeFullScreen { stop(keepingPositions: true, outcome: .cancelled) }
          return
        }
        pendingResume = nil
      }
      guard context?.accepts(owner) != false else {
        stop()
        return
      }
      if scene == .active && !wasPaused && restored?.paused != true {
        session.play()
      } else {
        session.pause()
      }
      // Orientation probing is advisory; cancelling it must never tear down an active player.
      if media.kind == .video, let asset = player?.currentItem?.asset,
        let track = try? await asset.loadTracks(withMediaType: .video).first,
        let size = try? await track.load(.naturalSize),
        let transform = try? await track.load(.preferredTransform)
      {
        guard generation == token, loadToken == currentLoad, !Task.isCancelled else { return }
        let display = CGRect(origin: .zero, size: size).applying(transform).standardized
        if display.width > 0, display.height > 0 {
          displayIsLandscape = display.width > display.height
        }
      }
      if generation == token, loadToken == currentLoad, !Task.isCancelled {
        recordGalleryEvent("started")
      }
    } catch {
      guard generation == token, loadToken == currentLoad else { return }
      if Task.isCancelled && nativeFullScreen { return }
      stop(keepingPositions: true, outcome: Task.isCancelled ? .cancelled : .failed)
      if !Task.isCancelled { playback.fail() }
    }
  }

  /// The gallery starts closing: playback pauses and the page puts the cover back at once;
  /// the session itself ends with the gallery (`stop()`), not before it has flown back.
  func beginDismissal() {
    _ = holdRate.end()
    session?.pause()
    dismissing = true
  }

  func sceneChanged(_ phase: ScenePhase) {
    scene = phase
    if phase != .active { endHoldPlaybackRate() }
    // AVKit may begin its system PiP transition after the scene becomes inactive.
    // Keep video running through that intermediate state; GIFs have no PiP transition.
    if pipState == .idle
      && (phase == .background || (phase == .inactive && mediaKind == .animatedGIF))
    {
      if let pendingResume {
        self.pendingResume = MediaPlaybackPosition(seconds: pendingResume.seconds, paused: true)
      }
      session?.pause()
    }
    // Returning to foreground never overrides a user's native pause selection.
    recordGalleryEvent("scene-changed")
    wakeRestoreWaiters()
  }
  func presents(_ media: Media, owner: AccountRef) -> Bool {
    self.media == media && self.owner == owner && player != nil
  }
  func nativeFullScreenChanged(_ active: Bool, generation token: UUID) {
    guard token == generation else { return }
    nativeFullScreen = active
    if active { endHoldPlaybackRate() }
  }
  func beginHoldPlaybackRate() {
    guard mediaKind == .video, !nativeFullScreen, let player,
      phase == .playing || phase == .buffering || player.rate > 0
    else { return }
    let nextRate = holdRate.begin(currentRate: player.rate)
    player.rate = nextRate
  }
  func updateHoldPlaybackRate(horizontalTranslation: Double) {
    guard holdRate.isActive, let player else { return }
    let nextRate = holdRate.update(horizontalTranslation: horizontalTranslation)
    if player.rate != nextRate { player.rate = nextRate }
  }
  func endHoldPlaybackRate() {
    guard let restored = holdRate.end() else { return }
    guard let player, phase != .paused, phase != .idle, endEvent == nil else { return }
    player.rate = restored
  }
  func onPipWillStart(_ token: UUID) {
    guard accepts(token), allowsPictureInPicture, pipState == .idle else { return }
    pipState = .starting
  }
  func onPipDidStart(_ token: UUID) {
    guard accepts(token), pipState == .starting else { return }
    pipState = .active
    wakeRestoreWaiters()
  }
  func onPipFailed(_ token: UUID) {
    guard accepts(token), pipState == .starting else { return }
    pipState = .idle
    if scene != .active { session?.pause() }
    wakeRestoreWaiters()
  }
  func onPipWillStop(_ token: UUID) {
    guard accepts(token), pipState == .active || pipState == .starting else { return }
    pipState = .stopping
    wakeRestoreWaiters()
  }
  func onPipDidStop(_ token: UUID) {
    guard accepts(token), pipState != .idle else { return }
    pipState = .idle
    if scene != .active { session?.pause() }
    wakeRestoreWaiters()
  }
  func restore(_ token: UUID, attached: Bool) -> Bool {
    attached && scene == .active && pipState != .idle && accepts(token) && owner != nil
  }
  /// The system can request restoration before the app's scene has returned to active.
  /// Accept only a live PiP request initially, then keep waiting through its terminal stop.
  func restoreWhenReady(
    _ token: UUID, attached: @MainActor () -> Bool, timeout: Duration = .seconds(3)
  ) async -> Bool {
    guard !Task.isCancelled, accepts(token), owner != nil, pipState != .idle else { return false }
    let expectedOwner = owner
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: timeout)
    while !Task.isCancelled && accepts(token) && owner == expectedOwner {
      let isAttached = attached()
      if scene == .active && isAttached { return true }
      let now = clock.now
      guard now < deadline else { return false }
      // A scene, PiP or close change wakes the wait at once; the short fallback only
      // rechecks the window attachment, which nothing announces.
      await waitForRestoreSignal(min(Self.restoreRecheck, now.duration(to: deadline)))
    }
    return false
  }
  private static let restoreRecheck = Duration.milliseconds(250)
  @ObservationIgnored private var restoreWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
  private func waitForRestoreSignal(_ interval: Duration) async {
    let id = UUID()
    await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        restoreWaiters[id] = continuation
        Task { @MainActor [weak self] in
          try? await Task.sleep(for: interval)
          self?.resumeRestoreWaiter(id)
        }
      }
    } onCancel: {
      Task { @MainActor [weak self] in self?.resumeRestoreWaiter(id) }
    }
  }
  private func resumeRestoreWaiter(_ id: UUID) {
    restoreWaiters.removeValue(forKey: id)?.resume()
  }
  private func wakeRestoreWaiters() {
    let waiters = restoreWaiters
    restoreWaiters = [:]
    for waiter in waiters.values { waiter.resume() }
  }

  func stop(ifGeneration token: UUID) {
    recordGalleryEvent("surface-dismantled", fields: ["tokenMatches": String(generation == token)])
    guard generation == token else { return }
    leavePage()
  }
  func leavePage() {
    rememberPosition()
    stop(keepingPositions: true)
  }
  private func rememberPosition() {
    guard let media, let owner, let session else { return }
    let value = pendingResume?.seconds ?? session.position ?? 0
    guard value.isFinite, value >= 0 else { return }
    let position = MediaPlaybackPosition(
      seconds: endEvent == nil ? value : 0,
      paused: (pendingResume?.paused ?? (phase == .paused)) || endEvent != nil)
    positions[media.id] = SavedPosition(version: MediaPlaybackVersion(media), position: position)
    resumeContext?.save(position, media: media, owner: owner)
  }
  func readyForDisplay(_ ready: Bool, generation token: UUID) {
    guard ready, accepts(token) else { return }
    playback.readyForDisplay()
  }
  func stop(keepingPositions: Bool = false, outcome: PlaybackOutcome = .cancelled) {
    recordGalleryEvent("stopping", fields: ["keepingPositions": String(keepingPositions)])
    rememberPosition()
    dismissing = false
    _ = holdRate.end()
    playback.reset(outcome: outcome)
    generation = UUID()
    endEvent = nil
    displayIsLandscape = nil
    playbackPlan = nil
    pendingResume = nil
    session?.stop()
    session = nil
    player = nil
    audioLease?.release()
    audioLease = nil
    pool?.release(claimID)
    pool = nil
    owner = nil
    media = nil
    resumeContext = nil
    mediaKind = nil
    allowsPictureInPicture = false
    pipState = .idle
    nativeFullScreen = false
    if !keepingPositions {
      positions = [:]
      progressOwner = nil
    }
    wakeRestoreWaiters()
    recordGalleryEvent("stopped")
  }
  private func accepts(_ token: UUID) -> Bool {
    token == generation && session != nil && phase != .idle && phase != .failed
      && (owner.map { resumeContext?.accepts($0) != false } == true)
  }
}
