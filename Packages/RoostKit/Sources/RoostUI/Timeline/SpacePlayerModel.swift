import AVFoundation
import Foundation
import Observation
import RoostDiagnostics
import RoostDomain
import RoostIdentity
import RoostMedia
import SwiftUI

/// Account-scoped playback model for native Space listening and Live Broadcast audio/replay.
/// Claims `InlinePlaybackPool` so only one media player is active in the scene, records
/// `PlaybackSpan` telemetry under `.space` / `.audioStream`, and stops immediately on teardown.
@MainActor @Observable
final class SpacePlayerModel {
  enum Target: Equatable {
    case space(String)
    case broadcast(String)
  }

  var phase: PlaybackPhase { playback.phase }
  var position: Double? { session?.position }
  private(set) var player: AVPlayer?
  private(set) var space: AudioSpaceSummary?
  private(set) var broadcast: LiveBroadcastSummary?
  private(set) var loading = false
  private(set) var loadError: AudioStreamSourceError?
  private(set) var generation = UUID()

  @ObservationIgnored private let playback: PlaybackState
  @ObservationIgnored private var session: (any InlinePlaybackSession)?
  @ObservationIgnored private var audioLease: (any GalleryAudioLease)?
  @ObservationIgnored private var streamTask: Task<Void, Never>?
  @ObservationIgnored private var streamToken = UUID()
  @ObservationIgnored private weak var pool: InlinePlaybackPool?
  @ObservationIgnored private let claimID = UUID()
  @ObservationIgnored private var owner: AccountRef?
  @ObservationIgnored private var target: Target?
  @ObservationIgnored private let makeSession:
    @MainActor (PlaybackPlan) -> any InlinePlaybackSession
  @ObservationIgnored private let acquireAudio: @MainActor () async throws -> any GalleryAudioLease

  init(
    diagnostics: Diagnostics = Diagnostics(category: .ui),
    makeSession: @escaping @MainActor (PlaybackPlan) -> any InlinePlaybackSession = {
      MediaPlayerSession($0, holdsAtEnd: true)
    },
    acquireAudio: @escaping @MainActor () async throws -> any GalleryAudioLease =
      acquireSystemGalleryAudio
  ) {
    self.makeSession = makeSession
    self.acquireAudio = acquireAudio
    playback = PlaybackState(diagnostics: diagnostics)
  }

  var canSeek: Bool {
    if let space { return space.replaySeekable && space.state == .replayAvailable }
    if let broadcast { return broadcast.replayAvailable && !broadcast.isLive }
    return false
  }

  var streamURL: URL? {
    space?.streamURL ?? broadcast?.streamURL
  }

  isolated deinit {
    // Releasing the page ends playback even when no disappearance was seen.
    streamTask?.cancel()
    session?.stop()
    audioLease?.release()
    pool?.release(claimID)
  }

  /// Returning to the page (from a pushed speaker profile, say) keeps the summary and the
  /// stream as they are; another target or account loads afresh.
  func loadIfNeeded(
    _ nextTarget: Target, owner: AccountRef, coordinator: AudioStreamCoordinator?,
    pool: InlinePlaybackPool?, environment: MediaEnvironment
  ) async {
    if target == nextTarget, self.owner == owner, space != nil || broadcast != nil { return }
    await load(
      nextTarget, owner: owner, coordinator: coordinator, pool: pool, environment: environment)
  }

  func load(
    _ nextTarget: Target, owner: AccountRef, coordinator: AudioStreamCoordinator?,
    pool: InlinePlaybackPool?, environment: MediaEnvironment
  ) async {
    stop()
    self.owner = owner
    target = nextTarget
    let token = generation
    guard let coordinator else {
      loadError = .unavailable
      return
    }
    loading = true
    loadError = nil
    do {
      switch nextTarget {
      case .space(let id):
        let summary = try await coordinator.loadSpace(id, owner: owner)
        guard isCurrent(owner, token) else { return }
        space = summary
      case .broadcast(let id):
        let summary = try await coordinator.loadBroadcast(id, owner: owner)
        guard isCurrent(owner, token) else { return }
        broadcast = summary
      }
      loading = false
      if let url = streamURL {
        streamTask?.cancel()
        streamTask = nil
        let attempt = UUID()
        streamToken = attempt
        await startStream(
          url: url, owner: owner, token: token, attempt: attempt, pool: pool,
          environment: environment)
      }
    } catch let streamError as AudioStreamSourceError {
      guard isCurrent(owner, token) else { return }
      loading = false
      loadError = streamError
    } catch {
      guard isCurrent(owner, token) else { return }
      loading = false
      loadError = .unavailable
    }
  }

  func togglePlayPause(pool: InlinePlaybackPool?, environment: MediaEnvironment) {
    guard let owner else { return }
    if phase == .playing || phase == .preparing || phase == .buffering {
      streamTask?.cancel()
      streamTask = nil
      streamToken = UUID()
      session?.pause()
      playback.receive(.paused)
      return
    }
    if phase == .paused, let session {
      session.play()
      return
    }
    if let url = streamURL {
      streamTask?.cancel()
      let token = generation
      let attempt = UUID()
      streamToken = attempt
      streamTask = Task {
        await startStream(
          url: url, owner: owner, token: token, attempt: attempt, pool: pool,
          environment: environment)
      }
    }
  }

  func seek(by deltaSeconds: Double) async {
    guard canSeek, let session else { return }
    let current = session.position ?? 0
    let targetSeconds = max(0, (current.isFinite ? current : 0) + deltaSeconds)
    await session.seek(to: targetSeconds)
  }

  func stop(outcome: PlaybackOutcome = .cancelled) {
    streamTask?.cancel()
    streamTask = nil
    streamToken = UUID()
    playback.reset(outcome: outcome)
    generation = UUID()
    loading = false
    loadError = nil
    space = nil
    broadcast = nil
    session?.stop()
    session = nil
    player = nil
    audioLease?.release()
    audioLease = nil
    pool?.release(claimID)
    pool = nil
    owner = nil
    target = nil
  }

  private func startStream(
    url: URL, owner: AccountRef, token: UUID, attempt: UUID, pool: InlinePlaybackPool?,
    environment: MediaEnvironment
  ) async {
    guard isCurrent(owner, token), streamToken == attempt else { return }
    playback.begin(surface: .space, kind: .audioStream)
    let acquired = try? await acquireAudio()
    guard isCurrent(owner, token), streamToken == attempt, !Task.isCancelled else {
      acquired?.release()
      return
    }
    audioLease?.release()
    audioLease = acquired
    self.pool = pool
    pool?.claim(claimID) { [weak self] in self?.stop() }
    let plan = PlaybackPlan(
      url: url,
      container: .hls,
      preferredPeakBitRate: InlinePlaybackPolicy.peakBitRate(environment),
      loops: false,
      startsMuted: false)
    let session = makeSession(plan)
    session.onFailure = { [weak self] in
      guard let self, self.isCurrent(owner, token) else { return }
      self.session?.stop()
      self.session = nil
      self.player = nil
      self.audioLease?.release()
      self.audioLease = nil
      self.pool?.release(self.claimID)
      self.pool = nil
      self.playback.fail()
    }
    session.onEnd = { [weak self] in
      guard let self, self.isCurrent(owner, token) else { return }
      self.playback.ended()
    }
    session.onControl = { [weak self] control in
      guard let self, self.isCurrent(owner, token) else { return }
      if control == .playing {
        self.playback.readyForDisplay()
      }
      self.playback.receive(control)
    }
    self.session?.stop()
    self.session = session
    player = session.player
    session.play()
  }

  private func isCurrent(_ expected: AccountRef, _ token: UUID) -> Bool {
    owner == expected && generation == token
  }
}
