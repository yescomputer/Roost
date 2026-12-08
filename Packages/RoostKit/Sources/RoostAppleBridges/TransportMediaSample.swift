import AVFoundation
import Foundation
import RoostMedia

nonisolated struct TransportMediaSample {
  let data: Data
  let format: CMFormatDescription
  let timing: CMSampleTimingInfo
  let keyframe: Bool
  let audio: Bool

  @available(iOS 26, macOS 26, *)
  func ready() -> CMReadySampleBuffer<CMSampleBuffer.DynamicContent> {
    let content = CMReadOnlyDataBlockBuffer(data)
    if audio {
      return CMReadySampleBuffer(
        CMReadySampleBuffer(
          compressedAudioDataBuffer: content, formatDescription: format,
          presentationTimeStamp: timing.presentationTimeStamp,
          packetDescriptions: [
            AudioStreamPacketDescription(
              mStartOffset: 0, mVariableFramesInPacket: 1024, mDataByteSize: UInt32(data.count))
          ]))
    }
    var attachments = CMSampleBuffer.SampleAttachments()
    attachments.isNotSync = !keyframe
    attachments.dependsOnOthers = !keyframe
    attachments.isDependedOnByOthers = true
    let properties = CMSampleBuffer.SamplePropertiesCollection(
      sampleCount: 1, sizes: .uniform(data.count), timings: .sequential(startingAt: timing),
      attachments: [attachments])
    var sample = CMReadySampleBuffer(
      dataBuffer: content, formatDescription: format, sampleProperties: properties)
    // The SDK 27 initializer drops per-sample attachments. Applying them afterward
    // preserves the sync table, so seeking does not start decoding on a P/B frame.
    sample.sampleProperties = properties
    return CMReadySampleBuffer(sample)
  }

  func legacy() throws -> CMSampleBuffer {
    var sample: CMSampleBuffer?
    let status: OSStatus
    if audio {
      var description = AudioStreamPacketDescription(
        mStartOffset: 0, mVariableFramesInPacket: 1024, mDataByteSize: UInt32(data.count))
      status = unsafe CMAudioSampleBufferCreateReadyWithPacketDescriptions(
        allocator: kCFAllocatorDefault, dataBuffer: try block(), formatDescription: format,
        sampleCount: 1, presentationTimeStamp: timing.presentationTimeStamp,
        packetDescriptions: &description, sampleBufferOut: &sample)
    } else {
      var time = timing
      var size = data.count
      status = unsafe CMSampleBufferCreateReady(
        allocator: kCFAllocatorDefault, dataBuffer: try block(), formatDescription: format,
        sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &time,
        sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample)
    }
    guard status == noErr, let sample else { throw HLSFailure.exportFailed }
    if !keyframe { sample.sampleAttachments[0][.notSync] = true }
    return sample
  }

  private func block() throws -> CMBlockBuffer {
    // An empty sample has no bytes to copy and would leave `baseAddress` nil below.
    guard !data.isEmpty else { throw HLSFailure.exportFailed }
    var buffer: CMBlockBuffer?
    guard
      unsafe CMBlockBufferCreateWithMemoryBlock(
        allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: data.count,
        blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
        offsetToData: 0, dataLength: data.count, flags: 0, blockBufferOut: &buffer) == noErr,
      let buffer
    else { throw HLSFailure.exportFailed }
    // The block was allocated with `data.count` bytes; the source pointer is used only for the
    // copy inside the closure.
    let status = unsafe data.withUnsafeBytes { bytes in
      guard let source = bytes.baseAddress else { return kCMBlockBufferBadPointerParameterErr }
      return unsafe CMBlockBufferReplaceDataBytes(
        with: source, blockBuffer: buffer, offsetIntoDestination: 0, dataLength: bytes.count)
    }
    guard status == noErr else { throw HLSFailure.exportFailed }
    return buffer
  }
}
