import Foundation
import RoostMedia

nonisolated enum TransportStreamKind: Sendable { case video, audio }

nonisolated struct TransportPacket {
  let kind: TransportStreamKind
  let bytes: [UInt8]
  let presentation: Int64
  let decode: Int64
}

/// Reads bounded PES units from a local 188-byte MPEG-TS stream. Whole movies stay on disk.
nonisolated final class MPEGTransportReader {
  private let input: FileHandle
  private var chunk = [UInt8]()
  private var offset = 0
  private var ended = false
  private var mapPID: Int?
  private var streams: [Int: TransportStreamKind] = [:]
  private var sections: [Int: [UInt8]] = [:]
  private var units: [Int: [UInt8]] = [:]
  private var counters: [Int: Int] = [:]
  private var timestamps: [Int: Int64] = [:]
  private var ready: [TransportPacket] = []
  var hasVideo: Bool { streams.values.contains(.video) }
  var hasAudio: Bool { streams.values.contains(.audio) }

  init(_ file: URL) throws { input = try FileHandle(forReadingFrom: file) }
  deinit { try? input.close() }

  func next() throws -> TransportPacket? {
    while ready.isEmpty {
      try Task.checkCancellation()
      if ended { return nil }
      if offset == chunk.count {
        chunk = Array(try input.read(upToCount: 188 * 256) ?? Data())
        offset = 0
        if chunk.isEmpty {
          ended = true
          for pid in units.keys.sorted() { try finish(pid) }
          continue
        }
        guard chunk.count.isMultiple(of: 188) else { throw HLSFailure.unsupportedLayout }
      }
      let packet = Array(chunk[offset..<(offset + 188)])
      offset += 188
      try accept(packet)
    }
    return ready.removeFirst()
  }

  private func accept(_ packet: [UInt8]) throws {
    guard packet[0] == 0x47, packet[1] & 0x80 == 0, packet[3] & 0xC0 == 0 else {
      throw HLSFailure.unsupportedLayout
    }
    let pid = Int(packet[1] & 0x1F) << 8 | Int(packet[2])
    let start = packet[1] & 0x40 != 0
    let adaptation = packet[3] >> 4 & 3
    guard adaptation != 0 else { throw HLSFailure.unsupportedLayout }
    if adaptation == 2 { return }
    var index = 4
    if adaptation == 3 { index += 1 + Int(packet[4]) }
    guard index <= 188 else { throw HLSFailure.unsupportedLayout }
    let payload = Array(packet[index...])
    if pid == 0 || pid == mapPID {
      try section(payload, pid: pid, start: start)
    } else if streams[pid] != nil {
      let counter = Int(packet[3] & 15)
      if let previous = counters[pid], counter != (previous + 1) % 16 {
        throw HLSFailure.unsupportedLayout
      }
      counters[pid] = counter
      if start { try finish(pid) }
      if start || units[pid] != nil {
        units[pid, default: []].append(contentsOf: payload)
        // This bounds one encoded access unit, not the downloaded file's size.
        guard units[pid, default: []].count <= 64 * 1024 * 1024 else {
          throw HLSFailure.unsupportedLayout
        }
      }
    }
  }

  private func section(_ payload: [UInt8], pid: Int, start: Bool) throws {
    guard !payload.isEmpty else { return }
    if start {
      let pointer = Int(payload[0]) + 1
      guard pointer <= payload.count else { throw HLSFailure.unsupportedLayout }
      sections[pid] = Array(payload[pointer...])
    } else if sections[pid] != nil {
      sections[pid, default: []].append(contentsOf: payload)
    }
    guard let bytes = sections[pid], bytes.count >= 3 else { return }
    let length = 3 + (Int(bytes[1] & 15) << 8 | Int(bytes[2]))
    guard length <= 1024, length >= 12 else { throw HLSFailure.unsupportedLayout }
    guard bytes.count >= length else { return }
    sections[pid] = nil
    if pid == 0 {
      guard bytes[0] == 0 else { throw HLSFailure.unsupportedLayout }
      var programs: [Int] = []
      for index in stride(from: 8, to: length - 4, by: 4) {
        guard index + 3 < length - 4 else { throw HLSFailure.unsupportedLayout }
        if bytes[index] != 0 || bytes[index + 1] != 0 {
          programs.append(Int(bytes[index + 2] & 31) << 8 | Int(bytes[index + 3]))
        }
      }
      guard programs.count == 1 else { throw HLSFailure.unsupportedLayout }
      mapPID = programs[0]
    } else {
      guard bytes[0] == 2, length >= 16 else { throw HLSFailure.unsupportedLayout }
      var index = 12 + (Int(bytes[10] & 15) << 8 | Int(bytes[11]))
      var found: [Int: TransportStreamKind] = [:]
      while index < length - 4 {
        guard index + 4 < length - 4 else { throw HLSFailure.unsupportedLayout }
        let streamPID = Int(bytes[index + 1] & 31) << 8 | Int(bytes[index + 2])
        switch bytes[index] {
        case 0x1B: found[streamPID] = .video
        case 0x0F: found[streamPID] = .audio
        case 0x15: break  // Timed ID3 metadata does not belong in the exported movie.
        default: throw HLSFailure.unsupportedLayout
        }
        index += 5 + (Int(bytes[index + 3] & 15) << 8 | Int(bytes[index + 4]))
      }
      guard index == length - 4, !found.isEmpty,
        found.values.filter({ $0 == .video }).count <= 1,
        found.values.filter({ $0 == .audio }).count <= 1,
        streams.isEmpty || streams == found
      else { throw HLSFailure.unsupportedLayout }
      streams = found
    }
  }

  private func finish(_ pid: Int) throws {
    guard let bytes = units.removeValue(forKey: pid), !bytes.isEmpty,
      let kind = streams[pid]
    else { return }
    guard bytes.count >= 14, Array(bytes.prefix(3)) == [0, 0, 1] else {
      throw HLSFailure.unsupportedLayout
    }
    let declared = Int(bytes[4]) << 8 | Int(bytes[5])
    let end = declared == 0 ? bytes.count : declared + 6
    let begin = 9 + Int(bytes[8])
    guard end <= bytes.count, begin < end, bytes[7] & 0x80 != 0, begin >= 14 else {
      throw HLSFailure.unsupportedLayout
    }
    var presentation = time(bytes, 9)
    if let previous = timestamps[pid] {
      let wrap = Int64(1) << 33
      let era = previous / wrap * wrap
      presentation += era
      if presentation - previous < -(wrap / 2) { presentation += wrap }
      if presentation - previous > wrap / 2 { presentation -= wrap }
    }
    timestamps[pid] = presentation
    var decode = presentation
    if bytes[7] & 0x40 != 0 {
      guard begin >= 19 else { throw HLSFailure.unsupportedLayout }
      let wrap = Int64(1) << 33
      decode += time(bytes, 14) - (presentation % wrap)
      if decode - presentation > wrap / 2 { decode -= wrap }
      if decode - presentation < -(wrap / 2) { decode += wrap }
    }
    ready.append(
      TransportPacket(
        kind: kind, bytes: Array(bytes[begin..<end]), presentation: presentation, decode: decode))
  }

  private func time(_ bytes: [UInt8], _ index: Int) -> Int64 {
    Int64(bytes[index] & 14) << 29 | Int64(bytes[index + 1]) << 22
      | Int64(bytes[index + 2] & 254) << 14 | Int64(bytes[index + 3]) << 7
      | Int64(bytes[index + 4] >> 1)
  }
}
