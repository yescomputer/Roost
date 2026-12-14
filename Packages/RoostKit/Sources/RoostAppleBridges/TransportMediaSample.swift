import AVFoundation
import Foundation
import RoostMedia

nonisolated struct TransportMediaSample {
  let data: Data
  let format: CMFormatDescription
  let timing: CMSampleTimingInfo
  let keyframe: Bool
  let audio: Bool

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
}
