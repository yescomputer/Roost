import AVFoundation
import AudioToolbox
import CoreMedia
import Foundation
import Testing

@testable import RoostMedia

struct CandidateMediaPreparationTests {
  @Test(arguments: [0.0, -1.0, Double.nan, .infinity, 140.001])
  func ordinaryPublishingRejectsUnsupportedDurationBeforeExport(seconds: Double) throws {
    let policy = try VideoUploadPreparation.publishingPolicy()
    #expect(throws: VideoPreparationError.unsupportedDuration) {
      try policy.validate(duration: seconds, width: 1920, height: 1080)
    }
  }

  @Test func ordinaryPublishingAccepts140SecondsWithinItsLocalByteBudget() throws {
    let policy = try VideoUploadPreparation.publishingPolicy()
    try policy.validate(duration: 140, width: 1920, height: 1080)
    #expect(policy.maximumOutputBytes == 512_000_000)
    // The broader offline preparation policy does not grant publishing entitlements.
    try VideoPreparationPolicy().validate(duration: 600, width: 1920, height: 1080)
  }

  private func fixture(_ name: String, suffix: String) throws -> URL {
    try #require(
      Bundle.module.url(
        forResource: name, withExtension: suffix, subdirectory: "Fixtures/CandidatePreparation"))
  }

  private func directory() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  }

  @Test(arguments: ["mov", "mp4"])
  func videoExportsAsH264AACWithoutChangingTheOriginal(suffix: String) async throws {
    let original = try fixture("video", suffix: suffix)
    let bytes = try Data(contentsOf: original)
    let root = directory()
    defer { try? FileManager.default.removeItem(at: root) }
    let prepared = try await VideoUploadPreparation.prepare(
      original, directory: root, policy: VideoPreparationPolicy())
    #expect(prepared.mediaType == "video/mp4" && prepared.byteCount > 0)
    #expect(prepared.durationSeconds > 0 && prepared.durationSeconds <= 2)
    #expect(try Data(contentsOf: original) == bytes)
    let asset = AVURLAsset(url: prepared.file)
    let video = try #require(try await asset.loadTracks(withMediaType: .video).first)
    let videoFormat = try #require(try await video.load(.formatDescriptions).first)
    #expect(CMFormatDescriptionGetMediaSubType(videoFormat) == kCMVideoCodecType_H264)
    let audio = try #require(try await asset.loadTracks(withMediaType: .audio).first)
    let audioFormat = try #require(try await audio.load(.formatDescriptions).first)
    #expect(CMFormatDescriptionGetMediaSubType(audioFormat) == kAudioFormatMPEG4AAC)
    #expect(try await asset.load(.metadata).isEmpty)
  }

  @Test(arguments: [Double.nan, .infinity, -1, 0, 601])
  func durationPolicyRejectsNonFiniteAndOutOfRangeValues(seconds: Double) throws {
    let policy = try VideoPreparationPolicy()
    #expect(throws: VideoPreparationError.unsupportedDuration) {
      try policy.validate(duration: seconds, width: 64, height: 32)
    }
  }

  @Test func invalidPoliciesAndDimensionsFailBeforeExport() throws {
    #expect(throws: VideoPreparationError.invalidPolicy) {
      try VideoPreparationPolicy(maximumOutputBytes: 0)
    }
    let policy = try VideoPreparationPolicy(maximumDimension: 100)
    for width in [Double.nan, .infinity, 0, -1, 101] {
      #expect(throws: VideoPreparationError.unsupportedDimensions) {
        try policy.validate(duration: 1, width: width, height: 32)
      }
    }
  }

  @Test func videoResourceAndStorageFailuresNeverLeavePartialOutput() async throws {
    let input = try fixture("video", suffix: "mov")
    let root = directory()
    defer { try? FileManager.default.removeItem(at: root) }
    await #expect(throws: VideoPreparationError.sourceTooLarge) {
      try await VideoUploadPreparation.prepare(
        input, directory: root, policy: VideoPreparationPolicy(maximumSourceBytes: 1))
    }
    await #expect(throws: VideoPreparationError.outputTooLarge) {
      try await VideoUploadPreparation.prepare(
        input, directory: root, policy: VideoPreparationPolicy(maximumOutputBytes: 1))
    }
    #expect((try? FileManager.default.contentsOfDirectory(atPath: root.path))?.isEmpty != false)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let blocked = root.appendingPathComponent("file-not-directory")
    try Data([1]).write(to: blocked)
    await #expect(throws: VideoPreparationError.storageFailed) {
      try await VideoUploadPreparation.prepare(
        input, directory: blocked, policy: VideoPreparationPolicy())
    }
  }

  @Test func nonVideoAndRemoteInputAreRefusedLocally() async throws {
    let root = directory()
    defer { try? FileManager.default.removeItem(at: root) }
    await #expect(throws: VideoPreparationError.unreadableSource) {
      try await VideoUploadPreparation.prepare(
        URL(string: "https://example.invalid/movie.mov")!, directory: root,
        policy: VideoPreparationPolicy())
    }
    await #expect(throws: VideoPreparationError.unsupportedMedia) {
      try await VideoUploadPreparation.prepare(
        fixture("animated", suffix: "gif"), directory: root, policy: VideoPreparationPolicy())
    }
  }

  @Test func gifCopyRetainsAnimationAndOriginalBytes() async throws {
    let input = try fixture("animated", suffix: "gif")
    let bytes = try Data(contentsOf: input)
    let root = directory()
    defer { try? FileManager.default.removeItem(at: root) }
    let prepared = try await AnimatedGIFPreparation.prepare(input, directory: root)
    #expect(prepared.frameCount == 2 && prepared.mediaType == "image/gif")
    #expect(prepared.byteCount == bytes.count)
    #expect(try Data(contentsOf: prepared.file) == bytes)
    #expect(try Data(contentsOf: input) == bytes)
  }

  @Test func staticAndOversizedGIFsAreNotSilentlyUploaded() async throws {
    let root = directory()
    defer { try? FileManager.default.removeItem(at: root) }
    await #expect(throws: GIFPreparationError.notAnimatedGIF) {
      try await AnimatedGIFPreparation.prepare(fixture("static", suffix: "gif"), directory: root)
    }
    await #expect(throws: GIFPreparationError.resourceLimit) {
      try await AnimatedGIFPreparation.prepare(
        fixture("animated", suffix: "gif"), directory: root, maximumBytes: 1)
    }
    await #expect(throws: GIFPreparationError.resourceLimit) {
      try await AnimatedGIFPreparation.prepare(
        fixture("animated", suffix: "gif"), directory: root, maximumDimension: 1)
    }
    #expect((try? FileManager.default.contentsOfDirectory(atPath: root.path))?.isEmpty != false)
  }

  @Test(arguments: [false, true])
  func aCancelledPreparationDoesNotCreateOutput(gif: Bool) async throws {
    let root = directory()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = try fixture(gif ? "animated" : "video", suffix: gif ? "gif" : "mov")
    let task = Task {
      unsafe withUnsafeCurrentTask { unsafe $0?.cancel() }
      if gif {
        _ = try await AnimatedGIFPreparation.prepare(file, directory: root)
      } else {
        _ = try await VideoUploadPreparation.prepare(
          file, directory: root, policy: VideoPreparationPolicy())
      }
    }
    await #expect(throws: CancellationError.self) { try await task.value }
    #expect(!FileManager.default.fileExists(atPath: root.path))
  }
}
