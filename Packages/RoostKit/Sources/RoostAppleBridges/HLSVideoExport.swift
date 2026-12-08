import AVFoundation
import Foundation
import RoostMedia

nonisolated enum HLSVideoExport {
  @concurrent static func export(video: URL, audio: URL?, output: URL, expectedDuration: Double)
    async throws
  {
    let videoAsset = localAsset(try await normalize(video))
    let source: AVAsset
    guard try await !videoAsset.load(.hasProtectedContent),
      !(try await videoAsset.loadTracks(withMediaType: .video)).isEmpty
    else {
      throw HLSFailure.unsupportedLayout
    }
    if let audio {
      let audioAsset = localAsset(try await normalize(audio))
      guard try await !audioAsset.load(.hasProtectedContent) else {
        throw HLSFailure.encryptedStream
      }
      let videos = try await videoAsset.loadTracks(withMediaType: .video)
      let audios = try await audioAsset.loadTracks(withMediaType: .audio)
      guard !audios.isEmpty else { throw HLSFailure.unsupportedLayout }
      let tracks = videos + audios
      var ranges: [CMTimeRange] = []
      for track in tracks { ranges.append(try await track.load(.timeRange)) }
      guard let start = ranges.map(\.start).min(by: { CMTimeCompare($0, $1) < 0 }) else {
        throw HLSFailure.unsupportedLayout
      }
      let composition = AVMutableComposition()
      for (track, range) in zip(tracks, ranges) {
        guard range.isValid, !range.isEmpty,
          let destination = composition.addMutableTrack(
            withMediaType: track.mediaType, preferredTrackID: kCMPersistentTrackID_Invalid)
        else {
          throw HLSFailure.unsupportedLayout
        }
        try destination.insertTimeRange(range, of: track, at: CMTimeSubtract(range.start, start))
        if track.mediaType == .video {
          destination.preferredTransform = try await track.load(.preferredTransform)
        }
      }
      source = composition
    } else {
      source = videoAsset
    }
    let duration = try await source.load(.duration).seconds
    guard duration.isFinite, duration > 0 else { throw HLSFailure.unsupportedLayout }
    guard Self.durationMatches(duration, expected: expectedDuration) else {
      throw HLSFailure.exportFailed
    }
    for preset in [AVAssetExportPresetPassthrough, AVAssetExportPresetHighestQuality] {
      try Task.checkCancellation()
      guard
        await AVAssetExportSession.compatibility(
          ofExportPreset: preset, with: source, outputFileType: .mp4),
        let exporter = AVAssetExportSession(asset: source, presetName: preset)
      else { continue }
      do { try await exporter.export(to: output, as: .mp4) } catch {
        try? FileManager.default.removeItem(at: output)
        if Task.isCancelled || error is CancellationError { throw CancellationError() }
        continue
      }
      try Task.checkCancellation()
      let actualDuration = try await localAsset(output).load(.duration).seconds
      guard Self.durationMatches(actualDuration, expected: expectedDuration) else {
        try? FileManager.default.removeItem(at: output)
        continue
      }
      return
    }
    throw HLSFailure.exportFailed
  }
  /// A sanity bound, not a frame-exact check: segment `#EXTINF` values are rounded and a
  /// passthrough copy can gain or lose a partial segment or an audio priming interval.
  static func durationMatches(_ actual: Double, expected: Double) -> Bool {
    guard actual.isFinite, actual > 0, expected.isFinite, expected > 0 else { return false }
    return abs(actual - expected) <= max(2, expected * 0.1)
  }
  private static func normalize(_ url: URL) async throws -> URL {
    guard url.pathExtension == "ts" else { return url }
    return try await TransportStreamExport(
      source: url, output: url.deletingPathExtension().appendingPathExtension("mp4")
    ).run()
  }
  private static func localAsset(_ url: URL) -> AVURLAsset {
    AVURLAsset(
      url: url,
      options: [
        AVURLAssetReferenceRestrictionsKey: NSNumber(
          value: AVAssetReferenceRestrictions.forbidAll.rawValue),
        AVURLAssetHTTPCookiesKey: [HTTPCookie](),
      ])
  }
}
