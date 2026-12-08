import RoostDiagnostics
import Synchronization
import Testing

@testable import RoostUI

struct VideoAccessLogSamplerTests {
  @Test func aggregatorTracksMonotonicTotalsAndClampsInvalidInputs() {
    var aggregator = VideoAccessLogAggregator()

    let ignored = aggregator.ingest(
      transferredBytes: -10, stallCount: -2, observedBitrate: .nan, indicatedBitrate: -1,
      segmentsDownloadedDuration: -5, surface: .gallery, kind: .video)
    #expect(ignored == nil)

    let first = aggregator.ingest(
      transferredBytes: 256_000, stallCount: 0, observedBitrate: 1_500_000,
      indicatedBitrate: 1_200_000, segmentsDownloadedDuration: 4.0, surface: .gallery, kind: .video)
    #expect(
      first
        == VideoPlaybackAccessSample(
          surface: .gallery, kind: .video, transferredBytes: 256_000, stallCount: 0,
          observedBitrate: 1_500_000, indicatedBitrate: 1_200_000, segmentsDownloadedDuration: 4.0))

    let second = aggregator.ingest(
      transferredBytes: 512_000, stallCount: 1, observedBitrate: 1_800_000,
      indicatedBitrate: 1_200_000, segmentsDownloadedDuration: 8.5, surface: .gallery, kind: .video)
    #expect(second?.transferredBytes == 512_000)
    #expect(second?.stallCount == 1)
    #expect(second?.segmentsDownloadedDuration == 8.5)

    aggregator.reset()
    #expect(aggregator.totalTransferredBytes == 0)
    #expect(aggregator.totalStallCount == 0)
  }

  @Test @MainActor func playbackStateRecordsAccessSampleOnlyWhileActive() {
    let observed = Mutex<[DiagnosticObservation]>([])
    let diagnostics = Diagnostics(category: .ui) { entry in
      observed.withLock { $0.append(entry) }
    }
    let state = PlaybackState(diagnostics: diagnostics)
    let sample = VideoPlaybackAccessSample(
      surface: .inline, kind: .video, transferredBytes: 128_000, stallCount: 1,
      observedBitrate: 900_000, indicatedBitrate: 800_000, segmentsDownloadedDuration: 2.0)

    state.recordAccessSample(sample)
    #expect(state.latestAccessSample == nil)
    #expect(observed.withLock { $0.isEmpty })

    state.begin(surface: .inline, kind: .video)
    state.recordAccessSample(sample)
    #expect(state.latestAccessSample == sample)
    let accessEvents = observed.withLock { entries in
      entries.compactMap { entry -> VideoPlaybackAccessSample? in
        if case .playbackAccess(let value) = entry { return value }
        return nil
      }
    }
    #expect(accessEvents == [sample])

    state.reset()
    #expect(state.latestAccessSample == nil)
  }
}
