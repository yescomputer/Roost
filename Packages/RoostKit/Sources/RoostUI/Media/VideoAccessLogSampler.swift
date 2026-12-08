import AVFoundation
import Foundation
import RoostDiagnostics

/// Pure cumulative-to-delta sanitizer for `AVPlayerItemAccessLogEvent` numeric counters.
/// Keeps only non-negative transport metrics and drops any negative or non-finite values.
nonisolated struct VideoAccessLogAggregator: Sendable, Equatable {
  public private(set) var totalTransferredBytes: Int64 = 0
  public private(set) var totalStallCount: Int = 0
  public private(set) var latestObservedBitrate: Double = 0
  public private(set) var latestIndicatedBitrate: Double = 0
  public private(set) var totalSegmentsDownloadedDuration: Double = 0

  mutating func ingest(
    transferredBytes: Int64, stallCount: Int, observedBitrate: Double, indicatedBitrate: Double,
    segmentsDownloadedDuration: Double, surface: PlaybackSurface, kind: PlaybackMediaKind
  ) -> VideoPlaybackAccessSample? {
    let clampedBytes = max(Int64(0), transferredBytes)
    let clampedStalls = max(0, stallCount)
    let clampedObserved =
      observedBitrate.isFinite && observedBitrate > 0 ? observedBitrate : 0
    let clampedIndicated =
      indicatedBitrate.isFinite && indicatedBitrate > 0 ? indicatedBitrate : 0
    let clampedDuration =
      segmentsDownloadedDuration.isFinite && segmentsDownloadedDuration > 0
      ? segmentsDownloadedDuration : 0

    let deltaBytes = max(Int64(0), clampedBytes - totalTransferredBytes)
    let deltaStalls = max(0, clampedStalls - totalStallCount)
    let deltaDuration = max(0, clampedDuration - totalSegmentsDownloadedDuration)

    totalTransferredBytes = max(totalTransferredBytes, clampedBytes)
    totalStallCount = max(totalStallCount, clampedStalls)
    latestObservedBitrate = clampedObserved
    latestIndicatedBitrate = clampedIndicated
    totalSegmentsDownloadedDuration = max(totalSegmentsDownloadedDuration, clampedDuration)

    guard deltaBytes > 0 || deltaStalls > 0 || clampedObserved > 0 || deltaDuration > 0 else {
      return nil
    }
    return VideoPlaybackAccessSample(
      surface: surface, kind: kind, transferredBytes: totalTransferredBytes,
      stallCount: totalStallCount, observedBitrate: latestObservedBitrate,
      indicatedBitrate: latestIndicatedBitrate,
      segmentsDownloadedDuration: totalSegmentsDownloadedDuration)
  }

  mutating func reset() {
    totalTransferredBytes = 0
    totalStallCount = 0
    latestObservedBitrate = 0
    latestIndicatedBitrate = 0
    totalSegmentsDownloadedDuration = 0
  }
}

/// Observes `.AVPlayerItemNewAccessLogEntry` on an active `AVPlayerItem` and emits sanitized,
/// value-free transport metrics (no URLs, media IDs, or hostnames).
@MainActor final class VideoAccessLogSampler {
  private var observer: (any NSObjectProtocol)?
  private var aggregator = VideoAccessLogAggregator()
  private var surface: PlaybackSurface = .inline
  private var kind: PlaybackMediaKind = .video
  private var onSample: (@MainActor @Sendable (VideoPlaybackAccessSample) -> Void)?

  func attach(
    to item: AVPlayerItem, surface: PlaybackSurface, kind: PlaybackMediaKind,
    onSample: @escaping @MainActor @Sendable (VideoPlaybackAccessSample) -> Void
  ) {
    stop()
    self.surface = surface
    self.kind = kind
    self.onSample = onSample
    observer = NotificationCenter.default.addObserver(
      forName: .AVPlayerItemNewAccessLogEntry, object: item, queue: .main
    ) { [weak self, weak item] _ in
      Task { @MainActor [weak self, weak item] in
        guard let self, let item else { return }
        self.sample(item)
      }
    }
    sample(item)
  }

  func stop() {
    if let observer { NotificationCenter.default.removeObserver(observer) }
    observer = nil
    onSample = nil
    aggregator.reset()
  }

  private func sample(_ item: AVPlayerItem) {
    guard let events = item.accessLog()?.events, !events.isEmpty else { return }
    let bytes = events.reduce(Int64(0)) { $0 + max(Int64(0), $1.numberOfBytesTransferred) }
    let stalls = events.reduce(0) { $0 + max(0, $1.numberOfStalls) }
    let duration = events.reduce(0.0) { $0 + max(0.0, $1.segmentsDownloadedDuration) }
    let observed = events.last?.observedBitrate ?? 0
    let indicated = events.last?.indicatedBitrate ?? 0
    guard
      let snapshot = aggregator.ingest(
        transferredBytes: bytes, stallCount: stalls, observedBitrate: observed,
        indicatedBitrate: indicated, segmentsDownloadedDuration: duration, surface: surface,
        kind: kind)
    else { return }
    onSample?(snapshot)
  }
}
