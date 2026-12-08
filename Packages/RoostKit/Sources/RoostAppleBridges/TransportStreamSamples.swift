import AVFoundation
import Foundation
import RoostMedia

nonisolated struct TransportStreamSamples {
  private var sps: [UInt8]?
  private var pps: [UInt8]?
  private(set) var videoFormat: CMVideoFormatDescription?
  private(set) var audioFormat: CMAudioFormatDescription?
  private var audioConfig: [UInt8]?

  mutating func video(_ packet: TransportPacket, duration: Int64) throws -> TransportMediaSample? {
    let units = try nals(packet.bytes)
    var data = Data()
    var keyframe = false
    var picture = false
    var delimiters = 0
    var firstSlices = 0
    for unit in units {
      switch unit[0] & 31 {
      case 7:
        if let sps, sps != unit { throw HLSFailure.unsupportedLayout }
        sps = unit
      case 8:
        if let pps, pps != unit { throw HLSFailure.unsupportedLayout }
        pps = unit
      case 9:
        delimiters += 1
        guard delimiters <= 1 else { throw HLSFailure.unsupportedLayout }
      default:
        let kind = unit[0] & 31
        guard !(2...4).contains(kind) else { throw HLSFailure.unsupportedLayout }
        if kind == 1 || kind == 5 {
          guard unit.count > 1 else { throw HLSFailure.unsupportedLayout }
          if unit[1] & 0x80 != 0 { firstSlices += 1 }
          guard firstSlices <= 1 else { throw HLSFailure.unsupportedLayout }
        }
        picture = picture || (1...5).contains(kind)
        keyframe = keyframe || kind == 5
        let size = UInt32(unit.count)
        data.append(contentsOf: [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: size >> $0) })
        data.append(contentsOf: unit)
      }
    }
    if videoFormat == nil, let sps, let pps {
      var description: CMFormatDescription?
      let status = sps.withUnsafeBufferPointer { s in
        pps.withUnsafeBufferPointer { p in
          // NAL units are never empty, so both base addresses exist; CoreMedia copies the
          // parameter sets before the closures return.
          let pointers = unsafe [s.baseAddress!, p.baseAddress!]
          let sizes = [s.count, p.count]
          return unsafe CMVideoFormatDescriptionCreateFromH264ParameterSets(
            allocator: kCFAllocatorDefault, parameterSetCount: 2,
            parameterSetPointers: pointers, parameterSetSizes: sizes, nalUnitHeaderLength: 4,
            formatDescriptionOut: &description)
        }
      }
      guard status == noErr, let description else { throw HLSFailure.unsupportedLayout }
      videoFormat = description
    }
    guard picture else { return nil }
    guard let videoFormat, duration > 0 else { throw HLSFailure.unsupportedLayout }
    return TransportMediaSample(
      data: data, format: videoFormat,
      timing: CMSampleTimingInfo(
        duration: CMTime(value: duration, timescale: 90000),
        presentationTimeStamp: CMTime(value: packet.presentation, timescale: 90000),
        decodeTimeStamp: CMTime(value: packet.decode, timescale: 90000)),
      keyframe: keyframe, audio: false)
  }

  mutating func audio(_ packet: TransportPacket) throws -> [TransportMediaSample] {
    let bytes = packet.bytes
    let rates = [
      96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350,
    ]
    var offset = 0
    var frame: Int64 = 0
    var samples: [TransportMediaSample] = []
    while offset < bytes.count {
      guard offset + 7 <= bytes.count, bytes[offset] == 0xFF, bytes[offset + 1] & 0xF6 == 0xF0
      else { throw HLSFailure.unsupportedLayout }
      let header = bytes[offset + 1] & 1 == 0 ? 9 : 7
      let frequency = Int(bytes[offset + 2] >> 2 & 15)
      let profile = bytes[offset + 2] >> 6
      let channels = (bytes[offset + 2] & 1) << 2 | bytes[offset + 3] >> 6
      let count =
        Int(bytes[offset + 3] & 3) << 11 | Int(bytes[offset + 4]) << 3
        | Int(bytes[offset + 5] >> 5)
      guard frequency < rates.count, profile == 1, channels > 0,
        count > header, offset + count <= bytes.count, bytes[offset + 6] & 3 == 0
      else { throw HLSFailure.unsupportedLayout }
      let config = [
        (profile + 1) << 3 | UInt8(frequency) >> 1, UInt8(frequency & 1) << 7 | channels << 3,
      ]
      if let audioConfig, audioConfig != config { throw HLSFailure.unsupportedLayout }
      if audioFormat == nil {
        var format = AudioStreamBasicDescription(
          mSampleRate: Double(rates[frequency]), mFormatID: kAudioFormatMPEG4AAC,
          mFormatFlags: 2, mBytesPerPacket: 0, mFramesPerPacket: 1024,
          mBytesPerFrame: 0, mChannelsPerFrame: UInt32(channels == 7 ? 8 : channels),
          mBitsPerChannel: 0, mReserved: 0)
        var description: CMAudioFormatDescription?
        // AVAssetWriter stores the AAC magic cookie as an ES descriptor. A bare
        // AudioSpecificConfig produces an invalid esds box that AVFoundation drops.
        let decoder: [UInt8] = [0x40, 0x15] + [UInt8](repeating: 0, count: 11) + [5, 2] + config
        let descriptor: [UInt8] = [0, 1, 0, 4, UInt8(decoder.count)] + decoder + [6, 1, 2]
        let cookie: [UInt8] = [3, UInt8(descriptor.count)] + descriptor
        let status = cookie.withUnsafeBytes { bytes in
          unsafe CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault, asbd: &format, layoutSize: 0, layout: nil,
            magicCookieSize: cookie.count, magicCookie: bytes.baseAddress,
            extensions: nil, formatDescriptionOut: &description)
        }
        guard status == noErr, let description else { throw HLSFailure.unsupportedLayout }
        audioFormat = description
        audioConfig = config
      }
      guard let audioFormat else { throw HLSFailure.unsupportedLayout }
      let data = Data(bytes[(offset + header)..<(offset + count)])
      let presentation = CMTimeAdd(
        CMTime(value: packet.presentation, timescale: 90000),
        CMTime(value: frame * 1024, timescale: Int32(rates[frequency])))
      samples.append(
        TransportMediaSample(
          data: data, format: audioFormat,
          timing: CMSampleTimingInfo(
            duration: CMTime(value: 1024, timescale: Int32(rates[frequency])),
            presentationTimeStamp: presentation, decodeTimeStamp: .invalid),
          keyframe: true, audio: true))
      offset += count
      frame += 1
    }
    return samples
  }

  private func nals(_ bytes: [UInt8]) throws -> [[UInt8]] {
    var units: [[UInt8]] = []
    var begin: Int?
    var index = 0
    while index + 2 < bytes.count {
      var prefix = 0
      if bytes[index] == 0, bytes[index + 1] == 0 {
        if bytes[index + 2] == 1 { prefix = 3 }
        if bytes[index + 2] == 0, index + 3 < bytes.count, bytes[index + 3] == 1 { prefix = 4 }
      }
      if prefix > 0 {
        if let begin, index > begin { units.append(Array(bytes[begin..<index])) }
        begin = index + prefix
        index += prefix
      } else {
        index += 1
      }
    }
    if let begin, begin < bytes.count { units.append(Array(bytes[begin...])) }
    guard !units.isEmpty else { throw HLSFailure.unsupportedLayout }
    return units
  }
}
