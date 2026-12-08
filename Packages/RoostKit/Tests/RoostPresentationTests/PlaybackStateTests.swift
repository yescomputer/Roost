import RoostDiagnostics
import Synchronization
import Testing

@testable import RoostUI

@MainActor struct PlaybackStateTests {
  @Test func playingRequiresTheFirstFrameAndReadinessIsMeasuredOnce() {
    let values = Mutex<[PlaybackMeasurement]>([])
    let state = PlaybackState(
      diagnostics: Diagnostics(category: .ui) { observation in
        if case .playback(let value) = observation { values.withLock { $0.append(value) } }
      })
    state.begin(surface: .inline, kind: .animatedGIF)
    state.receive(.playing)
    #expect(state.phase == .preparing && !state.hasFirstFrame)
    #expect(values.withLock { $0.isEmpty })
    state.readyForDisplay()
    #expect(state.phase == .playing && state.hasFirstFrame)
    state.readyForDisplay()
    state.receive(.playing)
    state.reset()
    #expect(values.withLock { $0.count } == 1)
    let first = values.withLock { $0.first }
    #expect(first?.interval == .firstFrame && first?.outcome == .ready)
    #expect(first?.surface == .inline && first?.kind == .animatedGIF)
    #expect((first?.seconds ?? -1) >= 0)
  }

  @Test func bufferingExcludesInitialWaitPauseResumeAndEnd() {
    let values = Mutex<[PlaybackMeasurement]>([])
    let state = PlaybackState(
      diagnostics: Diagnostics(category: .ui) { observation in
        if case .playback(let value) = observation { values.withLock { $0.append(value) } }
      })
    state.begin(surface: .gallery, kind: .video)
    state.readyForDisplay()
    state.receive(.waiting)
    #expect(state.phase == .buffering)
    state.receive(.paused)
    state.receive(.waiting)
    state.receive(.playing)
    #expect(values.withLock { $0.filter { $0.interval == .stall }.isEmpty })
    state.receive(.waiting)
    state.receive(.waiting)
    state.receive(.playing)
    state.receive(.waiting)
    state.receive(.paused)
    state.receive(.waiting)
    state.ended()
    #expect(state.phase == .paused)
    state.reset()
    #expect(
      values.withLock { $0.filter { $0.interval == .stall }.map(\.outcome) } == [.resumed, .paused])
  }

  @Test func failureAndCancellationCloseIntervalsWithoutReportingReadiness() {
    let values = Mutex<[PlaybackMeasurement]>([])
    let state = PlaybackState(
      diagnostics: Diagnostics(category: .ui) { observation in
        if case .playback(let value) = observation { values.withLock { $0.append(value) } }
      })
    state.begin(surface: .gallery, kind: .video)
    state.fail()
    state.readyForDisplay()
    state.receive(.playing)
    #expect(state.phase == .failed && !state.hasFirstFrame)
    state.begin(surface: .inline, kind: .video)
    state.reset()
    state.reset()
    #expect(values.withLock { $0.map(\.outcome) } == [.failed, .cancelled])
  }
}
