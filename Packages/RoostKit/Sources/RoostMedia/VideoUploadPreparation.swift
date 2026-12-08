import AVFoundation
import AudioToolbox
import CoreGraphics
import CoreMedia
public import Foundation
public import RoostDomain

public enum VideoPreparationError: Error, Sendable, Equatable {
  case invalidPolicy, unreadableSource, unsupportedMedia, sourceTooLarge, outputTooLarge
  case unsupportedDuration, unsupportedDimensions, storageFailed, exportFailed
}

/// Local resource limits, not X entitlements or remote upload limits.
public struct VideoPreparationPolicy: Sendable {
  public let maximumSourceBytes: Int
  public let maximumOutputBytes: Int
  public let maximumDurationSeconds: Double
  public let maximumDimension: Double
  public init(
    maximumSourceBytes: Int = 1024 * 1024 * 1024,
    maximumOutputBytes: Int = 1024 * 1024 * 1024,
    maximumDurationSeconds: Double = 600, maximumDimension: Double = 8192
  ) throws {
    guard maximumSourceBytes > 0, maximumOutputBytes > 0,
      maximumDurationSeconds.isFinite, maximumDurationSeconds > 0,
      maximumDimension.isFinite, maximumDimension >= 1
    else { throw VideoPreparationError.invalidPolicy }
    self.maximumSourceBytes = maximumSourceBytes
    self.maximumOutputBytes = maximumOutputBytes
    self.maximumDurationSeconds = maximumDurationSeconds
    self.maximumDimension = maximumDimension
  }

  public func validate(duration: Double, width: Double, height: Double) throws {
    guard duration.isFinite, duration > 0, duration <= maximumDurationSeconds else {
      throw VideoPreparationError.unsupportedDuration
    }
    guard width.isFinite, height.isFinite, width > 0, height > 0,
      width <= maximumDimension, height <= maximumDimension
    else { throw VideoPreparationError.unsupportedDimensions }
  }
}

public struct PreparedVideoUpload: Sendable, Equatable {
  public let file: URL
  public let byteCount: Int
  public let durationSeconds: Double
  public var mediaType: String { "video/mp4" }
}

public struct VideoEditSource: Sendable, Equatable {
  public let sha256: String
  public let duration: MediaEditTime
}

/// Local preparation with separate resource policy and remote upload review.
/// The original is retained; the caller owns the successful output and removes it when finished.
public enum VideoUploadPreparation {
  /// Local limits for ordinary single-video posts; Premium extensions are not enabled.
  /// The byte budget uses decimal MB, conservatively within X's published ordinary limit.
  public static let publishingMaximumBytes = 512_000_000
  public static let publishingSegmentBytes = 8 * 1024 * 1024
  public static let publishingMaximumDurationSeconds: Double = 140
  public static let editingMaximumSourceDurationSeconds: Double = 600

  @concurrent
  public static func inspectForEditing(_ file: URL) async throws -> VideoEditSource {
    let hash = try MediaEditSource.digest(file, maximumBytes: 1024 * 1024 * 1024)
    let asset = localAsset(file)
    guard try await asset.load(.isPlayable) else { throw VideoPreparationError.unsupportedMedia }
    let (video, _) = try await primaryTracks(asset)
    let duration = try await asset.load(.duration)
    let size = try await video.load(.naturalSize)
    let transform = try await video.load(.preferredTransform)
    let display = CGRect(origin: .zero, size: size).applying(transform).standardized
    try VideoPreparationPolicy().validate(
      duration: duration.seconds, width: display.width, height: display.height)
    let time = MediaEditTime(value: duration.value, timescale: duration.timescale)
    guard time.isValid else { throw VideoPreparationError.unsupportedDuration }
    try Task.checkCancellation()
    return VideoEditSource(sha256: hash, duration: time)
  }

  /// Checks a trim against the original's metadata without exporting: the source is the one
  /// the edit names, it is playable, and the selection lies within it and the posting limit.
  @concurrent
  public static func validateTrim(_ file: URL, edit: DraftMediaEdit) async throws {
    try MediaEditSource.validate(
      edit, file: file, mediaType: "video/mp4", maximumBytes: 1024 * 1024 * 1024)
    guard case .videoTrim(let trim) = edit.operation else { throw MediaEditError.invalidSelection }
    let asset = localAsset(file)
    guard try await asset.load(.isPlayable) else { throw VideoPreparationError.unsupportedMedia }
    let (track, _) = try await primaryTracks(asset)
    let sourceDuration = try await asset.load(.duration)
    let start = CMTime(value: trim.start.value, timescale: trim.start.timescale)
    let end = CMTime(value: trim.end.value, timescale: trim.end.timescale)
    guard CMTimeCompare(start, .zero) >= 0, CMTimeCompare(end, start) > 0,
      CMTimeCompare(end, sourceDuration) <= 0
    else { throw MediaEditError.invalidSelection }
    // The same limits the publishing export applies, read from metadata alone.
    let policy = try publishingPolicy()
    let size = try await track.load(.naturalSize)
    let transform = try await track.load(.preferredTransform)
    let display = CGRect(origin: .zero, size: size).applying(transform).standardized
    try VideoPreparationPolicy(
      maximumSourceBytes: policy.maximumSourceBytes,
      maximumDurationSeconds: editingMaximumSourceDurationSeconds,
      maximumDimension: policy.maximumDimension
    ).validate(duration: sourceDuration.seconds, width: size.width, height: size.height)
    let duration = CMTimeSubtract(end, start).seconds
    try policy.validate(duration: duration, width: size.width, height: size.height)
    try policy.validate(duration: duration, width: display.width, height: display.height)
    try Task.checkCancellation()
  }

  /// The movie's picture and sound: the first enabled, playable track of each kind, else the
  /// first one. Further tracks (a second camera angle, the extra audio of a spatial or audio-mix
  /// recording) are left out of the upload.
  private static func primaryTracks(_ asset: AVURLAsset) async throws
    -> (video: AVAssetTrack, audio: AVAssetTrack?)
  {
    let videos = try await asset.loadTracks(withMediaType: .video)
    let audio = try await asset.loadTracks(withMediaType: .audio)
    guard let video = try await primary(videos) else {
      throw VideoPreparationError.unsupportedMedia
    }
    return (video, try await primary(audio))
  }

  private static func primary(_ tracks: [AVAssetTrack]) async throws -> AVAssetTrack? {
    for track in tracks {
      let (enabled, playable) = try await track.load(.isEnabled, .isPlayable)
      if enabled && playable { return track }
    }
    return tracks.first
  }

  private static func localAsset(_ file: URL) -> AVURLAsset {
    AVURLAsset(
      url: file,
      options: [
        AVURLAssetReferenceRestrictionsKey: NSNumber(
          value: AVAssetReferenceRestrictions.forbidAll.rawValue),
        AVURLAssetHTTPCookiesKey: [HTTPCookie](),
      ])
  }

  public static func publishingPolicy() throws -> VideoPreparationPolicy {
    try VideoPreparationPolicy(
      maximumOutputBytes: publishingMaximumBytes,
      maximumDurationSeconds: publishingMaximumDurationSeconds)
  }
  @concurrent
  public static func prepare(
    _ source: URL, directory: URL, policy: VideoPreparationPolicy, edit: DraftMediaEdit? = nil
  )
    async throws -> PreparedVideoUpload
  {
    try Task.checkCancellation()
    guard source.isFileURL, directory.isFileURL else {
      throw VideoPreparationError.unreadableSource
    }
    let sourceValues: URLResourceValues
    do {
      sourceValues = try source.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
    } catch {
      throw VideoPreparationError.unreadableSource
    }
    guard sourceValues.isRegularFile == true, let bytes = sourceValues.fileSize, bytes > 0 else {
      throw VideoPreparationError.unreadableSource
    }
    guard bytes <= policy.maximumSourceBytes else { throw VideoPreparationError.sourceTooLarge }
    if let edit {
      try MediaEditSource.validate(
        edit, file: source, mediaType: "video/mp4", maximumBytes: policy.maximumSourceBytes)
      guard case .videoTrim = edit.operation else { throw MediaEditError.invalidSelection }
    }
    guard FileManager.default.isReadableFile(atPath: source.path) else {
      throw VideoPreparationError.unreadableSource
    }
    // The container is not sniffed: a QuickTime movie may start with `wide`, `free` or `mdat`.
    // AVFoundation decides whether it is playable. A local movie may contain data references to other files or the network. Reject all such
    // references instead of allowing AVFoundation to fetch them while inspecting/exporting it.
    let asset = localAsset(source)
    // Only the audio and video samples are exported. A composition carries no container,
    // user-data or iTunes metadata; an export session's metadata settings keep the last in MP4.
    let composition = AVMutableComposition()
    let duration: Double
    var rewrap = false
    do {
      guard try await asset.load(.isPlayable) else { throw VideoPreparationError.unsupportedMedia }
      let (track, primaryAudio) = try await primaryTracks(asset)
      let audio = primaryAudio.map { [$0] } ?? []
      let sourceDuration = try await asset.load(.duration)
      let selected: CMTimeRange?
      if let edit, case .videoTrim(let trim) = edit.operation {
        let start = CMTime(value: trim.start.value, timescale: trim.start.timescale)
        let end = CMTime(value: trim.end.value, timescale: trim.end.timescale)
        guard CMTimeCompare(start, .zero) >= 0, CMTimeCompare(end, start) > 0,
          CMTimeCompare(end, sourceDuration) <= 0
        else { throw MediaEditError.invalidSelection }
        selected = CMTimeRange(start: start, end: end)
        duration = CMTimeSubtract(end, start).seconds
      } else {
        selected = nil
        duration = sourceDuration.seconds
      }
      let size = try await track.load(.naturalSize)
      if selected != nil {
        try VideoPreparationPolicy(
          maximumSourceBytes: policy.maximumSourceBytes,
          maximumDurationSeconds: editingMaximumSourceDurationSeconds,
          maximumDimension: policy.maximumDimension
        ).validate(duration: sourceDuration.seconds, width: size.width, height: size.height)
      }
      try policy.validate(
        duration: duration, width: Double(size.width), height: Double(size.height))
      let transform = try await track.load(.preferredTransform)
      let display = CGRect(origin: .zero, size: size).applying(transform).standardized
      try policy.validate(
        duration: duration, width: Double(display.width), height: Double(display.height))
      // Retain encoded samples only for an uncut ordinary H.264/AAC movie. Always rebuild the
      // container from audio/video tracks so even this path removes source metadata.
      if selected == nil, bytes <= policy.maximumOutputBytes {
        rewrap = await canRewrap(track, audio: audio, display: display.size)
      }
      for source in [track] + audio {
        let range = try await source.load(.timeRange)
        if source.mediaType == .video, let selected {
          guard CMTimeCompare(selected.start, range.start) >= 0,
            CMTimeCompare(CMTimeRangeGetEnd(selected), CMTimeRangeGetEnd(range)) <= 0
          else { throw MediaEditError.invalidSelection }
        }
        let samples = selected.map { CMTimeRangeGetIntersection(range, otherRange: $0) } ?? range
        if samples.isEmpty { continue }
        guard
          let target = composition.addMutableTrack(
            withMediaType: source.mediaType, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw VideoPreparationError.unsupportedMedia }
        try target.insertTimeRange(
          samples, of: source,
          at: selected.map { CMTimeSubtract(samples.start, $0.start) } ?? range.start)
        if source.mediaType == .video { target.preferredTransform = transform }
      }
    } catch is CancellationError {
      throw CancellationError()
    } catch let error as VideoPreparationError {
      throw error
    } catch let error as MediaEditError {
      throw error
    } catch {
      if Task.isCancelled { throw CancellationError() }
      throw VideoPreparationError.unsupportedMedia
    }
    try Task.checkCancellation()
    if rewrap {
      rewrap = await AVAssetExportSession.compatibility(
        ofExportPreset: AVAssetExportPresetPassthrough, with: composition, outputFileType: .mp4)
    }
    try Task.checkCancellation()
    do {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    } catch {
      throw VideoPreparationError.storageFailed
    }
    if rewrap {
      do {
        return try await export(
          composition, directory: directory, preset: AVAssetExportPresetPassthrough, policy: policy)
      } catch VideoPreparationError.exportFailed {
        // Container compatibility is advisory. Retry once through the existing encoder, never
        // return the original file or a partially written passthrough result.
      } catch VideoPreparationError.outputTooLarge {
        // Container overhead can push an otherwise eligible source over the output budget.
      }
    }
    try Task.checkCancellation()
    return try await export(
      composition, directory: directory, preset: AVAssetExportPresetHighestQuality, policy: policy)
  }

  private static func canRewrap(_ video: AVAssetTrack, audio: [AVAssetTrack], display: CGSize)
    async -> Bool
  {
    do {
      let formats = try await video.load(.formatDescriptions)
      let rate = try await video.load(.nominalFrameRate)
      let bitrate = try await video.load(.estimatedDataRate)
      guard !formats.isEmpty, rate.isFinite, rate > 0, rate <= 60,
        bitrate.isFinite, bitrate > 0, bitrate <= 25_000_000,
        max(display.width, display.height) <= 1920,
        min(display.width, display.height) <= 1080,
        formats.allSatisfy({ CMFormatDescriptionGetMediaSubType($0) == kCMVideoCodecType_H264 })
      else { return false }
      for track in audio {
        let descriptions = try await track.load(.formatDescriptions)
        guard !descriptions.isEmpty,
          descriptions.allSatisfy({ description in
            // Copied out at once: the pointer belongs to `description`, which outlives the read.
            guard
              let info = unsafe CMAudioFormatDescriptionGetStreamBasicDescription(description)?
                .pointee
            else { return false }
            return info.mFormatID == kAudioFormatMPEG4AAC
              && (1...2).contains(info.mChannelsPerFrame)
              && info.mSampleRate.isFinite && info.mSampleRate > 0
              && info.mSampleRate <= 48_000
          })
        else { return false }
      }
      return true
    } catch { return false }
  }

  private static func export(
    _ composition: AVMutableComposition, directory: URL, preset: String,
    policy: VideoPreparationPolicy
  ) async throws -> PreparedVideoUpload {
    try Task.checkCancellation()
    guard let session = AVAssetExportSession(asset: composition, presetName: preset),
      session.supportedFileTypes.contains(.mp4)
    else { throw VideoPreparationError.exportFailed }
    session.shouldOptimizeForNetworkUse = true
    session.metadata = []
    session.metadataItemFilter = .forSharing()
    let output = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension("mp4")
    var completed = false
    defer { if !completed { try? FileManager.default.removeItem(at: output) } }
    do {
      // The async API propagates cancellation from this Task to the export session.
      try await session.export(to: output, as: .mp4)
      try Task.checkCancellation()
    } catch {
      if error is CancellationError || Task.isCancelled { throw CancellationError() }
      throw VideoPreparationError.exportFailed
    }
    let outputValues: URLResourceValues
    do {
      outputValues = try output.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
    } catch {
      throw VideoPreparationError.storageFailed
    }
    guard outputValues.isRegularFile == true, let count = outputValues.fileSize, count > 0 else {
      throw VideoPreparationError.exportFailed
    }
    guard count <= policy.maximumOutputBytes else { throw VideoPreparationError.outputTooLarge }
    // The export holds exactly the composition's samples; its in-memory duration is the
    // output's, without opening and probing the file just written.
    let measured = try await composition.load(.duration).seconds
    guard measured.isFinite, measured > 0, measured <= policy.maximumDurationSeconds else {
      throw VideoPreparationError.unsupportedDuration
    }
    try Task.checkCancellation()
    completed = true
    return PreparedVideoUpload(file: output, byteCount: count, durationSeconds: measured)
  }
}
