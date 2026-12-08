import Observation
import RoostDiagnostics

enum PlaybackPhase { case idle, preparing, buffering, playing, paused, failed }
enum PlaybackControl { case paused, waiting, playing }

/// Tracks explicit playback lifecycle (`preparing`, `buffering`, `playing`, `paused`, `failed`)
/// for inline, gallery, Space and live-broadcast players. Player creation or item readiness does
/// not imply first-frame display; the first-frame span closes at most once per playback session,
/// mid-playback stalls are measured separately, and user pauses, backgrounding or natural endings
/// are never counted as stalls.
@MainActor @Observable final class PlaybackState {
  private(set) var phase = PlaybackPhase.idle
  private(set) var hasFirstFrame = false
  private(set) var latestAccessSample: VideoPlaybackAccessSample?
  @ObservationIgnored private var control = PlaybackControl.waiting
  @ObservationIgnored private var played = false
  @ObservationIgnored private var firstFrame: PlaybackSpan?
  @ObservationIgnored private var stall: PlaybackSpan?
  @ObservationIgnored private var surface = PlaybackSurface.inline
  @ObservationIgnored private var kind = PlaybackMediaKind.video
  @ObservationIgnored private let diagnostics: Diagnostics
  init(diagnostics: Diagnostics = Diagnostics(category: .ui)) { self.diagnostics = diagnostics }

  func begin(surface: PlaybackSurface, kind: PlaybackMediaKind) {
    reset()
    self.surface = surface
    self.kind = kind
    phase = .preparing
    firstFrame = diagnostics.beginPlayback(.firstFrame, surface: surface, kind: kind)
  }
  func readyForDisplay() {
    guard phase != .idle, phase != .failed, !hasFirstFrame else { return }
    hasFirstFrame = true
    firstFrame?.end(.ready)
    firstFrame = nil
    update()
  }
  func receive(_ control: PlaybackControl) {
    guard phase != .idle, phase != .failed else { return }
    self.control = control
    update()
  }
  func recordAccessSample(_ sample: VideoPlaybackAccessSample) {
    guard phase != .idle, phase != .failed else { return }
    latestAccessSample = sample
    diagnostics.recordPlaybackAccess(sample)
  }
  func ended() {
    firstFrame?.end(.ended)
    firstFrame = nil
    stall?.end(.ended)
    stall = nil
    played = false
    control = .paused
    phase = .paused
  }
  func fail() {
    reset(outcome: .failed)
    phase = .failed
  }
  func reset(outcome: PlaybackOutcome = .cancelled) {
    firstFrame?.end(outcome)
    stall?.end(outcome)
    firstFrame = nil
    stall = nil
    played = false
    hasFirstFrame = false
    latestAccessSample = nil
    control = .waiting
    phase = .idle
  }
  private func update() {
    switch control {
    case .paused:
      stall?.end(.paused)
      stall = nil
      played = false
      phase = .paused
    case .playing where hasFirstFrame:
      stall?.end(.resumed)
      stall = nil
      played = true
      phase = .playing
    case .waiting where hasFirstFrame:
      phase = .buffering
      if played, stall == nil {
        stall = diagnostics.beginPlayback(.stall, surface: surface, kind: kind)
      }
    default: phase = .preparing
    }
  }
}
