import AVFoundation
import CoreGraphics
import CoreMedia
import Foundation
import Testing

@testable import RoostMedia

struct VideoRewrapPreparationTests {
  private func samples(_ asset: AVAsset, type: AVMediaType) async throws -> [Data] {
    let track = try #require(try await asset.loadTracks(withMediaType: type).first)
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
    reader.add(output)
    try #require(reader.startReading())
    var result: [Data] = []
    while let sample = output.copyNextSampleBuffer() {
      // AVAssetReader may emit empty edit-list markers between the encoded samples.
      if CMSampleBufferGetTotalSampleSize(sample) == 0 { continue }
      let block = try #require(CMSampleBufferGetDataBuffer(sample))
      result.append(try block.dataBytes())
    }
    try #require(reader.status == .completed)
    return result
  }

  /// A classic QuickTime movie whose first atom is not `ftyp`, carrying a second audio track as
  /// spatial or audio-mix recordings do, prepares with its primary picture and sound.
  @Test func quickTimeWithoutLeadingFileTypeAndExtraAudioTracksPrepares() async throws {
    let source = try #require(
      Bundle.module.url(
        forResource: "CandidatePreparation/video", withExtension: "mp4", subdirectory: "Fixtures"))
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let asset = AVURLAsset(url: source)
    let video = try #require(try await asset.loadTracks(withMediaType: .video).first)
    let audio = try #require(try await asset.loadTracks(withMediaType: .audio).first)
    let composition = AVMutableComposition()
    for track in [video, audio, audio] {
      let target = try #require(
        composition.addMutableTrack(
          withMediaType: track.mediaType, preferredTrackID: kCMPersistentTrackID_Invalid))
      let range = try await track.load(.timeRange)
      try target.insertTimeRange(range, of: track, at: range.start)
    }
    let movie = root.appendingPathComponent("multi.mov")
    let session = try #require(
      AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough))
    try await session.export(to: movie, as: .mov)
    #expect(try await AVURLAsset(url: movie).loadTracks(withMediaType: .audio).count == 2)
    var bytes = try Data(contentsOf: movie)
    if bytes[4..<8].elementsEqual("ftyp".utf8) {
      bytes.replaceSubrange(4..<8, with: Data("free".utf8))
      try bytes.write(to: movie)
    }
    let prepared = try await VideoUploadPreparation.prepare(
      movie, directory: root.appendingPathComponent("out"),
      policy: VideoUploadPreparation.publishingPolicy())
    let exported = AVURLAsset(url: prepared.file)
    #expect(try await exported.loadTracks(withMediaType: .video).count == 1)
    #expect(try await exported.loadTracks(withMediaType: .audio).count == 1)
  }

  @Test(arguments: ["CandidatePreparation/video", "MediaEdits/rotated"])
  func compatibleMoviesKeepEncodedVideoAudioAndOrientationWhileRemovingMetadata(name: String)
    async throws
  {
    let source = try #require(
      Bundle.module.url(forResource: name, withExtension: "mp4", subdirectory: "Fixtures"))
    let original = try Data(contentsOf: source)
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let asset = AVURLAsset(url: source)
    let sourceVideo = try #require(try await asset.loadTracks(withMediaType: .video).first)
    let sourceSize = try await sourceVideo.load(.naturalSize)
    let sourceTransform = try await sourceVideo.load(.preferredTransform)
    let before = try await samples(asset, type: .video)
    try #require(!before.isEmpty)
    let prepared = try await VideoUploadPreparation.prepare(
      source, directory: root, policy: VideoUploadPreparation.publishingPolicy())
    let exported = AVURLAsset(url: prepared.file)
    #expect(try await samples(exported, type: .video) == before)
    if try await !asset.loadTracks(withMediaType: .audio).isEmpty {
      let originalAudio = Data(try await samples(asset, type: .audio).joined())
      let exportedAudio = Data(try await samples(exported, type: .audio).joined())
      // Rebuilding the edit list can discard AAC encoder priming packets. Audible packets
      // must still be the source's contiguous encoded bytes, with no second encoding.
      try #require(!exportedAudio.isEmpty)
      #expect(originalAudio.range(of: exportedAudio) != nil)
    }
    let video = try #require(try await exported.loadTracks(withMediaType: .video).first)
    let size = try await video.load(.naturalSize)
    let transform = try await video.load(.preferredTransform)
    #expect(size == sourceSize && transform == sourceTransform)
    #expect(try await exported.load(.metadata).isEmpty)
    let outputBytes = try Data(contentsOf: prepared.file)
    #expect(prepared.file != source && prepared.byteCount == outputBytes.count)
    #expect(try Data(contentsOf: source) == original)
  }
}
