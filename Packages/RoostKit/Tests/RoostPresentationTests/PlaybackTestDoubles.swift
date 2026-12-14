import AVFoundation
import Foundation
import RoostDiagnostics
import RoostDomain
import RoostMedia
import Synchronization
import Testing

@testable import RoostUI

/// A playback session without a player that counts its calls. `pause()` reports `.paused` only
/// with `reportsPause`; otherwise it does nothing, like the default pause of a session without a
/// player.
@MainActor final class PlaybackSessionDouble: InlinePlaybackSession {
  var player: AVPlayer? { nil }
  var onEnd: (@MainActor @Sendable () -> Void)?
  var onFailure: (@MainActor @Sendable () -> Void)?
  var onControl: (@MainActor @Sendable (PlaybackControl) -> Void)?
  var onSeek: (@MainActor (Double) async -> Void)?
  var played = 0
  var paused = 0
  var stopped = 0
  var updated: [PlaybackPlan] = []
  private let reportsPause: Bool

  init(reportsPause: Bool = false) { self.reportsPause = reportsPause }

  func update(_ plan: PlaybackPlan) { updated.append(plan) }
  func seek(to seconds: Double) async {
    await onSeek?(seconds)
  }
  func play() {
    played += 1
    onControl?(.playing)
  }
  func pause() {
    guard reportsPause else { return }
    paused += 1
    onControl?(.paused)
  }
  func stop() {
    stopped += 1
    onEnd = nil
    onFailure = nil
    onControl = nil
  }
}

/// Media access that is granted at once unless held or rejected; it never loads an image.
actor ImageAccessDouble: ImageLoading {
  private var pending: CheckedContinuation<Void, Never>?
  private let events = AsyncStream<Void>.makeStream(bufferingPolicy: .unbounded)
  private var held: Bool
  private var rejected = false

  /// With `held`, every access check waits for `release()` from the start.
  init(held: Bool = false) { self.held = held }

  /// Each later access check waits for `release()`.
  func hold() { held = true }
  /// Each later access check fails once released.
  func reject() { rejected = true }
  /// Yields once whenever an access check starts waiting.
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

/// An audio lease that counts its releases.
@MainActor final class AudioLeaseDouble: GalleryAudioLease {
  var releases = 0
  func release() { releases += 1 }
}

/// A one-second 320×180 MP4 at `url`.
func playbackMedia(
  _ kind: MediaKind = .video, id: String, url: String = "https://example.test/video.mp4"
) throws -> Media {
  Media(
    id: .remote(id), kind: kind, previewURL: nil, alt: nil, width: 320, height: 180,
    durationMilliseconds: 1_000,
    variants: [
      MediaVariant(url: try #require(URL(string: url)), contentType: "video/mp4", bitrate: nil)
    ])
}

/// What diagnostics observed, in order, after `pick` chose the observations to keep.
final class DiagnosticsLog<Value: Sendable>: Sendable {
  private let values = Mutex<[Value]>([])

  func diagnostics(_ pick: @escaping @Sendable (DiagnosticObservation) -> Value?) -> Diagnostics {
    Diagnostics(category: .ui) { observation in
      if let value = pick(observation) { self.values.withLock { $0.append(value) } }
    }
  }

  func withLock<Result>(_ body: ([Value]) -> Result) -> Result {
    values.withLock { body($0) }
  }
}

extension DiagnosticsLog where Value == PlaybackMeasurement {
  /// Diagnostics that keep each playback measurement.
  var playback: Diagnostics {
    diagnostics { observation in
      if case .playback(let value) = observation { return value }
      return nil
    }
  }
}
