import AVFoundation
import Foundation
import RoostMedia

/// iOS does not open local TS files as AVURLAssets. Rewrap clear AVC/AAC samples first.
actor TransportStreamExport {
  private let source: URL
  private let output: URL
  private var video: AVAssetWriterInput.SampleBufferReceiver?
  private var audio: AVAssetWriterInput.SampleBufferReceiver?
  init(source: URL, output: URL) {
    self.source = source
    self.output = output
  }

  func run() async throws -> URL {
    let reader = try MPEGTransportReader(source)
    var formats = TransportStreamSamples()
    var start: Int64?
    while let packet = try reader.next() {
      start = min(start ?? packet.presentation, packet.presentation)
      switch packet.kind {
      case .video: _ = try formats.video(packet, duration: 3000)
      case .audio: _ = try formats.audio(packet)
      }
      if formats.videoFormat != nil || !reader.hasVideo,
        formats.audioFormat != nil || !reader.hasAudio
      {
        break
      }
    }
    guard let start, formats.videoFormat != nil || formats.audioFormat != nil else {
      throw HLSFailure.unsupportedLayout
    }
    let writer = try AVAssetWriter(outputURL: output, fileType: .mp4)
    video = try formats.videoFormat.map {
      try Self.makeInputReceiver(writer: writer, kind: .video, format: $0)
    }
    audio = try formats.audioFormat.map {
      try Self.makeInputReceiver(writer: writer, kind: .audio, format: $0)
    }
    guard writer.startWriting() else { throw HLSFailure.exportFailed }
    writer.startSession(atSourceTime: CMTime(value: start, timescale: 90000))
    do {
      // Independent readers prevent one track's backpressure from starving the other.
      async let videos: Void = feed(.video)
      async let audios: Void = feed(.audio)
      _ = try await (videos, audios)
      try Task.checkCancellation()
      await writer.finishWriting()
      guard writer.status == .completed else { throw HLSFailure.exportFailed }
      let tracks = try await AVURLAsset(url: output).loadTracks(withMediaType: .audio)
      guard tracks.count == (formats.audioFormat == nil ? 0 : 1) else {
        throw HLSFailure.exportFailed
      }
    } catch {
      writer.cancelWriting()
      throw error
    }
    return output
  }

  private func feed(_ kind: TransportStreamKind) async throws {
    guard let input = kind == .video ? video : audio else { return }
    defer { input.finish() }
    let reader = try MPEGTransportReader(source)
    var samples = TransportStreamSamples()
    var previous: TransportPacket?
    var duration: Int64 = 3000
    while let packet = try reader.next() {
      guard packet.kind == kind else { continue }
      if kind == .audio {
        for sample in try samples.audio(packet) {
          try Task.checkCancellation()
          try await input.append(sample.ready())
        }
      } else {
        if let previous {
          duration = packet.decode - previous.decode
          guard duration > 0 else { throw HLSFailure.unsupportedLayout }
          if let sample = try samples.video(previous, duration: duration) {
            try Task.checkCancellation()
            try await input.append(sample.ready())
          }
        }
        previous = packet
      }
      await Task.yield()
    }
    if let previous, let sample = try samples.video(previous, duration: duration) {
      try Task.checkCancellation()
      try await input.append(sample.ready())
    }
  }

  private static func makeInputReceiver(
    writer: AVAssetWriter, kind: AVMediaType, format: CMFormatDescription
  ) throws -> AVAssetWriterInput.SampleBufferReceiver {
    let input = AVAssetWriterInput(mediaType: kind, outputSettings: nil, sourceFormatHint: format)
    guard writer.canAdd(input) else { throw HLSFailure.unsupportedLayout }
    return writer.inputReceiver(for: input)
  }
}
