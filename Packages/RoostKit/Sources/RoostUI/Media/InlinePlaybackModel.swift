import AVFoundation
import Foundation
import Observation
import RoostDiagnostics
import RoostDomain
import RoostIdentity
import RoostMedia

/// One video per scene, with the silent GIFs on screen beside it. A newly claimed video stops and
/// releases the previous one, and a player that covers the page also stops the GIFs; selection is driven by the active reading list controller rather than per-tile nomination.
@MainActor @Observable final class InlinePlaybackPool {
  #if DEBUG
    @ObservationIgnored var debugProbeSink = DebugProbeSink()

    func makeMediaSession(plan: PlaybackPlan) -> any InlinePlaybackSession {
      MediaPlayerSession(plan, playbackURL: debugProbeSink.playbackURL)
    }
  #else
    func makeMediaSession(plan: PlaybackPlan) -> any InlinePlaybackSession {
      MediaPlayerSession(plan)
    }
  #endif
  /// Currently selected inline tile ID for the active scene. `InlineMediaTile.body` intentionally
  /// does not observe this property; per-tile selection is pushed directly to affected tiles by
  /// `TimelineInlinePlaybackCoordinator` so sibling tiles do not re-evaluate.
  private(set) var selected: UUID?
  @ObservationIgnored private var activeOwnerID: UUID?

  func setSelected(_ id: UUID?, owner ownerID: UUID) {
    if id != nil {
      activeOwnerID = ownerID
      if selected != id { selected = id }
    } else if activeOwnerID == ownerID {
      activeOwnerID = nil
      if selected != nil { selected = nil }
    }
  }

  func clearOwner(_ ownerID: UUID) {
    if activeOwnerID == ownerID {
      activeOwnerID = nil
      if selected != nil { selected = nil }
    }
  }

  enum Claim {
    /// The gallery or a Space: stops everything else.
    case exclusive
    /// An inline video: stops the previous video or exclusive player, not the GIFs.
    case video
    /// An inline GIF: silent, so it stops nothing.
    case looping
  }

  private var current: (id: UUID, stop: @MainActor () -> Void)?
  private var looping: [UUID: @MainActor () -> Void] = [:]
  func claim(_ id: UUID, as claim: Claim = .exclusive, stop: @escaping @MainActor () -> Void) {
    if claim == .looping {
      looping[id] = stop
      return
    }
    if claim == .exclusive {
      let previous = looping
      looping = [:]
      for (loopingID, stop) in previous where loopingID != id { stop() }
    }
    if current?.id != id {
      let previous = current
      current = nil
      previous?.stop()
    }
    current = (id, stop)
  }
  func release(_ id: UUID) {
    looping[id] = nil
    if current?.id == id { current = nil }
  }
}

@MainActor protocol InlinePlaybackSession: AnyObject {
  var player: AVPlayer? { get }
  var onEnd: (@MainActor @Sendable () -> Void)? { get set }
  var onFailure: (@MainActor @Sendable () -> Void)? { get set }
  var onControl: (@MainActor @Sendable (PlaybackControl) -> Void)? { get set }
  var position: Double? { get }
  func observeAccessLog(
    surface: PlaybackSurface, kind: PlaybackMediaKind,
    onSample: @escaping @MainActor @Sendable (VideoPlaybackAccessSample) -> Void
  )
  func seek(to seconds: Double) async
  /// Applies a new bit-rate or resolution ceiling to the live stream in place.
  func update(_ plan: PlaybackPlan)
  func play()
  func pause()
  func stop()
}

extension PlaybackPlan {
  /// The same stream: only its preferred bit rate or resolution differs, which the live item
  /// takes without a new player.
  func continues(as next: PlaybackPlan) -> Bool {
    url == next.url && container == next.container && loops == next.loops
      && startsMuted == next.startsMuted
  }
}

extension InlinePlaybackSession {
  func observeAccessLog(
    surface: PlaybackSurface, kind: PlaybackMediaKind,
    onSample: @escaping @MainActor @Sendable (VideoPlaybackAccessSample) -> Void
  ) {}
  func pause() { player?.pause() }
  func update(_ plan: PlaybackPlan) {}
  var position: Double? { player?.currentTime().seconds }
  func seek(to seconds: Double) async {
    guard let player else { return }
    _ = await player.seek(
      to: CMTime(seconds: seconds, preferredTimescale: 600),
      toleranceBefore: .zero, toleranceAfter: .zero)
  }
}

/// Shared by inline tiles and the gallery so both observe item and GIF looper failures.
@MainActor final class MediaPlayerSession: InlinePlaybackSession {
  private let queue = AVQueuePlayer()
  private var looper: AVPlayerLooper?
  private var looperObservation: NSKeyValueObservation?
  private var initialItemObservation: NSKeyValueObservation?
  private var observer: (any NSObjectProtocol)?
  private var currentItemObservation: NSKeyValueObservation?
  private var statusObservation: NSKeyValueObservation?
  private var controlObservation: NSKeyValueObservation?
  private let accessLogSampler = VideoAccessLogSampler()
  private var accessLogTarget:
    (
      surface: PlaybackSurface, kind: PlaybackMediaKind,
      handler: @MainActor @Sendable (VideoPlaybackAccessSample) -> Void
    )?
  private var stopped = false
  var onEnd: (@MainActor @Sendable () -> Void)?
  var onFailure: (@MainActor @Sendable () -> Void)?
  var onControl: (@MainActor @Sendable (PlaybackControl) -> Void)?
  var player: AVPlayer? { queue }
  #if DEBUG
    init(_ plan: PlaybackPlan, holdsAtEnd: Bool = false, playbackURL: ((URL) -> URL?)? = nil) {
      let resolvedURL = playbackURL?(plan.url) ?? plan.url
      let asset = AVURLAsset(url: resolvedURL, options: [AVURLAssetHTTPCookiesKey: [HTTPCookie]()])
      let item = AVPlayerItem(asset: asset)
      configure(item: item, plan: plan, holdsAtEnd: holdsAtEnd)
    }
  #else
    init(_ plan: PlaybackPlan, holdsAtEnd: Bool = false) {
      let asset = AVURLAsset(url: plan.url, options: [AVURLAssetHTTPCookiesKey: [HTTPCookie]()])
      let item = AVPlayerItem(asset: asset)
      configure(item: item, plan: plan, holdsAtEnd: holdsAtEnd)
    }
  #endif
  private static func apply(_ plan: PlaybackPlan, to item: AVPlayerItem) {
    item.preferredPeakBitRate = plan.preferredPeakBitRate ?? 0
    item.preferredMaximumResolution =
      plan.preferredShortEdge.map { CGSize(width: $0 * 16 / 9, height: $0 * 16 / 9) } ?? .zero
  }
  func update(_ plan: PlaybackPlan) {
    guard !stopped else { return }
    for item in queue.items() { Self.apply(plan, to: item) }
  }
  private func configure(item: AVPlayerItem, plan: PlaybackPlan, holdsAtEnd: Bool) {
    Self.apply(plan, to: item)
    queue.isMuted = plan.startsMuted
    if holdsAtEnd && !plan.loops { queue.actionAtItemEnd = .pause }
    if plan.loops {
      let looper = AVPlayerLooper(player: queue, templateItem: item)
      self.looper = looper
      // A looper whose item cannot load gives up and empties the queue, so the item status
      // below never reports that failure; the looper's own status does.
      looperObservation = looper.observe(\.status, options: [.initial, .new]) {
        [weak self] looper, _ in
        let failed = looper.status == .failed
        Task { @MainActor [weak self] in
          guard failed, let self, !self.stopped else { return }
          self.onFailure?()
        }
      }
    } else {
      // AVQueuePlayer can discard a failed item before the current-item callback reaches the
      // main actor. Observe the submitted item directly, capturing failure before it is lost.
      initialItemObservation = item.observe(\.status, options: [.initial, .new]) {
        [weak self] item, _ in
        let failed = item.status == .failed
        Task { @MainActor [weak self] in
          guard failed, let self, !self.stopped else { return }
          self.onFailure?()
        }
      }
      queue.insert(item, after: nil)
      observer = NotificationCenter.default.addObserver(
        forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main
      ) { [weak self] _ in
        Task { @MainActor [weak self] in
          guard let self, !self.stopped else { return }
          self.onEnd?()
        }
      }
    }
    controlObservation = queue.observe(\.timeControlStatus, options: [.initial, .new]) {
      [weak self] _, _ in
      Task { @MainActor [weak self] in
        guard let self, !self.stopped else { return }
        // Read the current state on the owning actor instead of replaying a stale KVO sample.
        switch self.queue.timeControlStatus {
        case .paused: self.onControl?(.paused)
        case .waitingToPlayAtSpecifiedRate:
          if self.queue.currentItem != nil { self.onControl?(.waiting) }
        case .playing: self.onControl?(.playing)
        @unknown default: self.onControl?(.waiting)
        }
      }
    }
    currentItemObservation = queue.observe(\.currentItem, options: [.initial, .new]) {
      [weak self] _, _ in
      Task { @MainActor [weak self] in self?.observeCurrentItem() }
    }
  }
  func observeAccessLog(
    surface: PlaybackSurface, kind: PlaybackMediaKind,
    onSample: @escaping @MainActor @Sendable (VideoPlaybackAccessSample) -> Void
  ) {
    guard !stopped else { return }
    accessLogTarget = (surface, kind, onSample)
    if let item = queue.currentItem {
      accessLogSampler.attach(to: item, surface: surface, kind: kind, onSample: onSample)
    }
  }
  private func observeCurrentItem() {
    statusObservation?.invalidate()
    statusObservation = nil
    accessLogSampler.stop()
    guard !stopped, let item = queue.currentItem else { return }
    if let target = accessLogTarget {
      accessLogSampler.attach(
        to: item, surface: target.surface, kind: target.kind, onSample: target.handler)
    }
    statusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] _, _ in
      Task { @MainActor [weak self] in
        guard let self, !self.stopped, self.queue.currentItem?.status == .failed else { return }
        self.onFailure?()
      }
    }
  }
  func play() { queue.play() }
  func pause() {
    queue.pause()
    onControl?(.paused)
  }
  func stop() {
    stopped = true
    accessLogSampler.stop()
    accessLogTarget = nil
    controlObservation?.invalidate()
    controlObservation = nil
    currentItemObservation?.invalidate()
    currentItemObservation = nil
    looperObservation?.invalidate()
    looperObservation = nil
    initialItemObservation?.invalidate()
    initialItemObservation = nil
    statusObservation?.invalidate()
    statusObservation = nil
    queue.pause()
    looper?.disableLooping()
    looper = nil
    queue.removeAllItems()
    if let observer { NotificationCenter.default.removeObserver(observer) }
    observer = nil
    onEnd = nil
    onFailure = nil
    onControl = nil
  }
}

@MainActor @Observable final class InlinePlaybackModel: LazyStateInitializable {
  var position: Double? { session?.position }
  var phase: PlaybackPhase { playback.phase }
  var firstFrameReady: Bool { playback.hasFirstFrame }
  @ObservationIgnored private let playback: PlaybackState
  private(set) var player: AVPlayer?
  private(set) var completed = false
  /// Per-tile controller-driven and manual interaction state. Mutating these on the outgoing and
  /// incoming tiles leaves sibling `InlineMediaTile` views completely untouched.
  private(set) var isSelectedByController = false
  private(set) var isVisibleInViewport = false
  private(set) var isPlaybackSuspended = false
  private(set) var isManualRequest = false
  private(set) var isPausedByUser = false
  private(set) var manualAttempt: UInt64 = 0
  @ObservationIgnored let id = UUID()
  private(set) var generation: UInt64 = 0
  @ObservationIgnored private var input: Input?
  private struct Input: Equatable {
    let media: Media
    let owner: AccountRef
    let context: MediaPlaybackContext?
  }
  @ObservationIgnored private var session: (any InlinePlaybackSession)?
  @ObservationIgnored private weak var pool: InlinePlaybackPool?
  @ObservationIgnored private var plan: PlaybackPlan?
  @ObservationIgnored private var userPaused = false
  @ObservationIgnored private var pendingResumePosition: Double?
  @ObservationIgnored private var loadToken: UInt64 = 0
  @ObservationIgnored var onPoolEvicted: (@MainActor () -> Void)?
  @ObservationIgnored private let makeSession:
    (@MainActor (PlaybackPlan) -> any InlinePlaybackSession)?

  convenience init() {
    self.init(diagnostics: Diagnostics(category: .ui), makeSession: nil)
  }

  init(
    diagnostics: Diagnostics = Diagnostics(category: .ui),
    makeSession: (@MainActor (PlaybackPlan) -> any InlinePlaybackSession)? = nil
  ) {
    self.makeSession = makeSession
    playback = PlaybackState(diagnostics: diagnostics)
  }
  var hasActiveSession: Bool { session != nil }
  func setControllerSelected(_ selected: Bool) {
    if isSelectedByController != selected { isSelectedByController = selected }
  }
  func setVisibleInViewport(_ visible: Bool) {
    if isVisibleInViewport != visible { isVisibleInViewport = visible }
  }
  func setPlaybackSuspended(_ suspended: Bool) {
    if isPlaybackSuspended != suspended { isPlaybackSuspended = suspended }
  }
  func markManualPlay() {
    if isPausedByUser { isPausedByUser = false }
    if !isManualRequest { isManualRequest = true }
    manualAttempt &+= 1
  }
  func markManualPause() {
    if !isPausedByUser { isPausedByUser = true }
    if isManualRequest { isManualRequest = false }
    pause()
  }
  func markCompleted() {
    if !isPausedByUser { isPausedByUser = true }
    if isManualRequest { isManualRequest = false }
  }
  func clearManualRequest() {
    if isManualRequest { isManualRequest = false }
  }
  func resetTileForOffscreen() {
    if isVisibleInViewport { isVisibleInViewport = false }
    if isSelectedByController { isSelectedByController = false }
    if isManualRequest { isManualRequest = false }
    if isPausedByUser { isPausedByUser = false }
    if isPlaybackSuspended { isPlaybackSuspended = false }
    stop()
  }
  func presents(_ media: Media, owner: AccountRef, context: MediaPlaybackContext?) -> Bool {
    session != nil && input == Input(media: media, owner: owner, context: context)
      && context?.accepts(owner) != false
  }
  func start(
    media: Media, owner: AccountRef, images: any ImageLoading, pool: InlinePlaybackPool,
    environment: MediaEnvironment, quality: VideoQuality = .auto, manual: Bool = true,
    context: MediaPlaybackContext? = nil
  ) async {
    let nextInput = Input(media: media, owner: owner, context: context)
    let nextPlan = VideoPlanner.playback(
      media.variants.map { VideoCandidate(variant: $0) }, kind: media.kind,
      quality: quality, environment: environment,
      startsMuted: input == nextInput
        ? (plan?.startsMuted ?? (!manual || media.kind == .animatedGIF))
        : (!manual || media.kind == .animatedGIF))
    if input == nextInput, let session, let current = plan, let nextPlan,
      current.continues(as: nextPlan)
    {
      // A network, Low Power or quality change on the same stream adjusts the live item.
      if current != nextPlan {
        session.update(nextPlan)
        plan = nextPlan
      }
      let token = generation
      loadToken &+= 1
      let currentLoad = loadToken
      do {
        try await images.validateAccess(.account(owner))
        try Task.checkCancellation()
        guard generation == token, loadToken == currentLoad else { return }
        guard context?.accepts(owner) != false else {
          stop()
          return
        }
        if userPaused && !manual {
          session.pause()
        } else {
          userPaused = false
          session.play()
        }
      } catch {
        // A cancelled task (SwiftUI restarting it) keeps the session it chose to keep.
        guard generation == token, loadToken == currentLoad, !Task.isCancelled else { return }
        stop(outcome: .failed)
        playback.fail()
      }
      return
    }
    let previous =
      input == nextInput
      ? MediaPlaybackPosition(
        seconds: pendingResumePosition ?? session?.position ?? 0, paused: userPaused) : nil
    stop()
    input = nextInput
    playback.begin(surface: .inline, kind: media.kind == .animatedGIF ? .animatedGIF : .video)
    let token = generation
    loadToken &+= 1
    let currentLoad = loadToken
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
        playback.fail()
        return
      }
      self.pool = pool
      pool.claim(id, as: media.kind == .animatedGIF ? .looping : .video) { [weak self] in
        self?.onPoolEvicted?()
        self?.stop()
      }
      let restored = context?.position(media: media, owner: owner) ?? previous
      // A pause issued while authorization was pending wins over the original start intent.
      userPaused = userPaused || (!manual && restored?.paused == true)
      self.plan = plan
      let session = makeSession?(plan) ?? pool.makeMediaSession(plan: plan)
      session.onEnd = { [weak self] in
        guard let self, self.accepts(token) else { return }
        self.userPaused = true
        self.stop(outcome: .ended)
        context?.save(.init(seconds: 0, paused: true), media: media, owner: owner)
        self.completed = true
      }
      session.onFailure = { [weak self] in
        guard let self, self.accepts(token) else { return }
        self.stop(outcome: .failed)
        self.playback.fail()
      }
      session.onControl = { [weak self] control in
        guard let self, self.accepts(token) else { return }
        self.playback.receive(control)
      }
      session.observeAccessLog(
        surface: .inline, kind: media.kind == .animatedGIF ? .animatedGIF : .video
      ) { [weak self] sample in
        guard let self, self.accepts(token) else { return }
        self.playback.recordAccessSample(sample)
      }
      self.session = session
      player = session.player
      if let progress = restored?.seconds, progress.isFinite, progress > 0 {
        // Until the seek completes, the new player's zero is not a valid checkpoint.
        pendingResumePosition = progress
        await session.seek(to: progress)
        guard generation == token, loadToken == currentLoad else { return }
        try Task.checkCancellation()
        pendingResumePosition = nil
      }
      guard context?.accepts(owner) != false else {
        stop()
        return
      }
      if userPaused { session.pause() } else { session.play() }
    } catch {
      guard generation == token, loadToken == currentLoad else { return }
      stop(outcome: Task.isCancelled ? .cancelled : .failed)
      if !Task.isCancelled { playback.fail() }
    }
  }
  func readyForDisplay(_ ready: Bool, generation token: UInt64) {
    guard ready, accepts(token) else { return }
    playback.readyForDisplay()
  }
  func pause() {
    guard let input, input.context?.accepts(input.owner) != false,
      phase != .idle, phase != .failed
    else { return }
    userPaused = true
    session?.pause()
    playback.receive(.paused)
    rememberPosition()
  }
  /// Pauses for a temporary cover (drawer, sheet, Control Center) without the person's pause:
  /// the player and its buffer stay, and the tile plays on when it is active again.
  func suspend() {
    guard session != nil, phase != .idle, phase != .failed else { return }
    session?.pause()
    playback.receive(.paused)
    rememberPosition()
  }
  private func rememberPosition() {
    guard let input, let context = input.context else { return }
    let seconds: Double
    if let session {
      seconds = pendingResumePosition ?? session.position ?? 0
    } else {
      guard userPaused else { return }
      // Authorization can still be pending. Preserve a known target instead of saving zero
      // from a player that does not yet exist; a new media item starts paused at its origin.
      seconds = context.position(media: input.media, owner: input.owner)?.seconds ?? 0
    }
    context.save(
      MediaPlaybackPosition(seconds: seconds, paused: userPaused),
      media: input.media, owner: input.owner)
  }
  private func accepts(_ token: UInt64) -> Bool {
    guard token == generation, session != nil, let input else { return false }
    return input.context?.accepts(input.owner) != false
  }
  func stop(outcome: PlaybackOutcome = .cancelled) {
    guard
      session != nil || player != nil || input != nil || phase != .idle || pool != nil
        || completed
    else {
      return
    }
    rememberPosition()
    playback.reset(outcome: outcome)
    generation &+= 1
    if completed { completed = false }
    input = nil
    plan = nil
    userPaused = false
    pendingResumePosition = nil
    session?.stop()
    session = nil
    if player != nil { player = nil }
    pool?.release(id)
    pool = nil
  }
}
