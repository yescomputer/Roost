import AVFoundation
import AudioToolbox
import CoreGraphics
import CoreMedia
import Foundation
import RoostDomain
import Testing

@testable import RoostMedia

struct VideoTrimPreparationTests {
  private func fixture(_ name: String) throws -> URL {
    try #require(
      Bundle.module.url(
        forResource: name, withExtension: "mp4", subdirectory: "Fixtures/MediaEdits"))
  }
  private func directory() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  }
  private func edit(_ source: VideoEditSource, start: Int64, end: Int64) -> DraftMediaEdit {
    DraftMediaEdit(
      sourceSHA256: source.sha256,
      operation: .videoTrim(
        MediaVideoTrim(
          start: .init(value: start, timescale: 600), end: .init(value: end, timescale: 600))))
  }
  private func pixel(_ image: CGImage) throws -> [UInt8] {
    let context = try #require(
      unsafe CGContext(
        data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
    let data = try unsafe #require(context.data).assumingMemoryBound(to: UInt8.self)
    return unsafe Array(UnsafeBufferPointer(start: data, count: 4))
  }
  private func audioSamples(_ asset: AVAsset) async throws -> [Int16] {
    let audio = try #require(try await asset.loadTracks(withMediaType: .audio).first)
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(
      track: audio,
      outputSettings: [
        AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 8000, AVNumberOfChannelsKey: 1,
        AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
        AVLinearPCMIsNonInterleaved: false,
      ])
    reader.add(output)
    try #require(reader.startReading())
    var data = Data()
    while let sample = output.copyNextSampleBuffer(),
      let block = CMSampleBufferGetDataBuffer(sample)
    {
      data.append(try block.dataBytes())
    }
    try #require(reader.status == .completed)
    return unsafe data.withUnsafeBytes { bytes in unsafe Array(bytes.bindMemory(to: Int16.self)) }
  }
  private func frequency(_ samples: ArraySlice<Int16>) -> Double {
    let values = Array(samples)
    let rising = zip(values, values.dropFirst()).filter { $0.0 <= 0 && $0.1 > 0 }.count
    return Double(rising) * 8000 / Double(values.count)
  }

  @Test(arguments: ["segments", "rotated"])
  func nonKeyframeTrimSelectsColorAndMatchingAudioAtZeroAndKeepsRotationAndOriginal(name: String)
    async throws
  {
    let source = try fixture(name)
    let original = try Data(contentsOf: source)
    let root = directory()
    defer { try? FileManager.default.removeItem(at: root) }
    let info = try await VideoUploadPreparation.inspectForEditing(source)
    let result = try await VideoUploadPreparation.prepare(
      source, directory: root,
      policy: VideoUploadPreparation.publishingPolicy(), edit: edit(info, start: 1501, end: 2701))
    #expect(abs(result.durationSeconds - 2) < 0.05 && result.byteCount > 0)
    let asset = AVURLAsset(url: result.file)
    let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
    let size = try await track.load(.naturalSize)
    let transform = try await track.load(.preferredTransform)
    let display = CGRect(origin: .zero, size: size).applying(transform).standardized
    #expect(Int(display.width) == (name == "rotated" ? 80 : 128))
    #expect(Int(display.height) == (name == "rotated" ? 128 : 80))
    let generator = AVAssetImageGenerator(asset: asset)
    generator.appliesPreferredTrackTransform = true
    generator.requestedTimeToleranceBefore = .zero
    generator.requestedTimeToleranceAfter = .zero
    let first = try await generator.image(at: CMTime(value: 120, timescale: 600))
    let last = try await generator.image(at: CMTime(value: 1050, timescale: 600))
    let green = try pixel(first.image)
    let blue = try pixel(last.image)
    #expect(green[1] > green[0] + 40 && green[1] > green[2] + 40)
    #expect(blue[2] > blue[0] + 100 && blue[2] > blue[1] + 100)
    #expect(abs(first.actualTime.seconds - 0.2) < 1.0 / 24)
    let samples = try await audioSamples(asset)
    #expect(samples.count >= 15_500 && samples.count <= 16_500)
    let greenTone = frequency(samples[800..<4800])
    let blueTone = frequency(samples.suffix(3200))
    #expect(abs(greenTone - 660) < 20 && abs(blueTone - 880) < 20)
    #expect(try await asset.load(.metadata).isEmpty)
    #expect(try Data(contentsOf: source) == original)
  }

  @Test func aLongLocalSourceCanProduceAnOrdinaryClipButCannotPublishWholeOrOverBudget()
    async throws
  {
    let source = try fixture("long-source")
    let root = directory()
    defer { try? FileManager.default.removeItem(at: root) }
    let info = try await VideoUploadPreparation.inspectForEditing(source)
    #expect(info.duration.seconds == 142)
    await #expect(throws: VideoPreparationError.unsupportedDuration) {
      try await VideoUploadPreparation.prepare(
        source, directory: root, policy: VideoUploadPreparation.publishingPolicy())
    }
    let prepared = try await VideoUploadPreparation.prepare(
      source, directory: root,
      policy: VideoUploadPreparation.publishingPolicy(),
      edit: edit(info, start: 84_000, end: 85_200))
    #expect(abs(prepared.durationSeconds - 2) < 0.05)
    #expect(try await AVURLAsset(url: prepared.file).loadTracks(withMediaType: .audio).isEmpty)
    await #expect(throws: VideoPreparationError.unsupportedDuration) {
      try await VideoUploadPreparation.prepare(
        source, directory: root, policy: VideoUploadPreparation.publishingPolicy(),
        edit: edit(info, start: 0, end: 84_001))
    }
    let boundary = try await VideoUploadPreparation.prepare(
      source, directory: root,
      policy: VideoUploadPreparation.publishingPolicy(), edit: edit(info, start: 1200, end: 85_200))
    #expect(boundary.durationSeconds == 140)
  }

  @Test func invalidAndChangedSelectionsOutputLimitsAndCancellationLeaveNoPartialFiles()
    async throws
  {
    let source = try fixture("segments")
    let info = try await VideoUploadPreparation.inspectForEditing(source)
    let root = directory()
    defer { try? FileManager.default.removeItem(at: root) }
    for range in [(0, 0), (1200, 600), (0, 4800)] {
      await #expect(throws: MediaEditError.invalidSelection) {
        try await VideoUploadPreparation.prepare(
          source, directory: root, policy: VideoUploadPreparation.publishingPolicy(),
          edit: edit(info, start: Int64(range.0), end: Int64(range.1)))
      }
    }
    let changed = DraftMediaEdit(
      sourceSHA256: String(repeating: "0", count: 64),
      operation: edit(info, start: 600, end: 1800).operation)
    await #expect(throws: MediaEditError.sourceChanged) {
      try await VideoUploadPreparation.prepare(
        source, directory: root, policy: VideoUploadPreparation.publishingPolicy(), edit: changed)
    }
    await #expect(throws: VideoPreparationError.outputTooLarge) {
      try await VideoUploadPreparation.prepare(
        source, directory: root, policy: VideoPreparationPolicy(maximumOutputBytes: 1),
        edit: edit(info, start: 600, end: 1800))
    }
    #expect((try? FileManager.default.contentsOfDirectory(atPath: root.path))?.isEmpty != false)
    let task = Task {
      unsafe withUnsafeCurrentTask { unsafe $0?.cancel() }
      return try await VideoUploadPreparation.prepare(
        source, directory: root, policy: VideoUploadPreparation.publishingPolicy(),
        edit: edit(info, start: 600, end: 1800))
    }
    await #expect(throws: CancellationError.self) { try await task.value }
    #expect((try? FileManager.default.contentsOfDirectory(atPath: root.path))?.isEmpty != false)
  }
}
