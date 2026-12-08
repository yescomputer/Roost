public import Foundation

public enum HLSFailure: Error, Sendable, Equatable {
  case invalidPlaylist, liveStream, encryptedStream, unsupportedLayout, exportFailed
}

public struct HLSByteRange: Sendable, Hashable {
  public let offset: Int64
  public let length: Int64
}

public struct HLSResource: Sendable, Hashable {
  public let url: URL
  public let range: HLSByteRange?
}

public struct HLSSegment: Sendable, Equatable {
  public let resource: HLSResource
  public let initialization: HLSResource?
  public let duration: Double
}

public struct HLSVariant: Sendable, Equatable {
  public let url: URL
  public let bandwidth: Int64
  public let pixels: Int64
  public let audioGroup: String?
}

public struct HLSAudio: Sendable, Equatable {
  public let url: URL?
  public let group: String
  public let isDefault: Bool
}

public enum HLSPlaylist: Sendable, Equatable {
  case master(variants: [HLSVariant], audio: [HLSAudio])
  case media([HLSSegment])

  /// Only metadata is bounded in memory. Media resources are streamed to disk separately.
  public static let maximumManifestBytes: Int64 = 4 * 1024 * 1024

  public static func parse(_ text: String, base: URL) throws -> Self {
    guard text.utf8.count <= maximumManifestBytes else { throw HLSFailure.invalidPlaylist }
    // A UTF-8 byte order mark before `#EXTM3U` is allowed.
    let body = text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
    let lines = body.split(whereSeparator: \.isNewline).map {
      $0.trimmingCharacters(in: .whitespaces)
    }
    guard lines.first == "#EXTM3U" else { throw HLSFailure.invalidPlaylist }
    var variants: [HLSVariant] = []
    var audio: [HLSAudio] = []
    var segments: [HLSSegment] = []
    var pendingVariant: [String: String]?
    var pendingRange: String?
    var initialization: HLSResource?
    var hasDuration = false
    var segmentDuration = 0.0
    var ended = false
    for line in lines.dropFirst() where !line.isEmpty {
      if line.hasPrefix("#EXT-X-STREAM-INF:") {
        guard pendingVariant == nil else { throw HLSFailure.invalidPlaylist }
        pendingVariant = try attributes(line)
      } else if line.hasPrefix("#EXT-X-MEDIA:") {
        let values = try attributes(line)
        if values["TYPE"] == "AUDIO", let group = values["GROUP-ID"] {
          audio.append(
            HLSAudio(
              url: try values["URI"].map { try resolve($0, base: base) }, group: group,
              isDefault: values["DEFAULT"] == "YES"))
        }
      } else if line.hasPrefix("#EXT-X-KEY:") || line.hasPrefix("#EXT-X-SESSION-KEY:") {
        guard try attributes(line)["METHOD"] == "NONE" else { throw HLSFailure.encryptedStream }
      } else if line.hasPrefix("#EXT-X-MAP:") {
        let values = try attributes(line)
        guard let uri = values["URI"] else { throw HLSFailure.invalidPlaylist }
        let resource = HLSResource(
          url: try resolve(uri, base: base),
          range: try values["BYTERANGE"].map { try byteRange($0, previousEnd: 0) })
        guard segments.isEmpty || resource == initialization else {
          throw HLSFailure.unsupportedLayout
        }
        initialization = resource
      } else if line.hasPrefix("#EXT-X-BYTERANGE:") {
        guard pendingRange == nil else { throw HLSFailure.invalidPlaylist }
        pendingRange = String(line.dropFirst("#EXT-X-BYTERANGE:".count))
      } else if line.hasPrefix("#EXTINF:") {
        guard !hasDuration,
          let rawDuration = line.dropFirst("#EXTINF:".count).split(separator: ",").first,
          let duration = Double(rawDuration),
          duration.isFinite, duration > 0
        else { throw HLSFailure.invalidPlaylist }
        hasDuration = true
        segmentDuration = duration
      } else if line == "#EXT-X-ENDLIST" {
        ended = true
      } else if line.hasPrefix("#EXT-X-PART:") {
        // Low-latency partial segments repeat the full segments listed beside them; a playlist
        // of parts only still ends without segments below.
        continue
      } else if line == "#EXT-X-GAP" || (line == "#EXT-X-DISCONTINUITY" && !segments.isEmpty) {
        throw HLSFailure.unsupportedLayout
      } else if !line.hasPrefix("#") {
        let url = try resolve(line, base: base)
        if let values = pendingVariant {
          let bandwidth = Int64(values["AVERAGE-BANDWIDTH"] ?? values["BANDWIDTH"] ?? "")
          guard let bandwidth, bandwidth > 0 else { throw HLSFailure.invalidPlaylist }
          let dimensions = (values["RESOLUTION"] ?? "").split(separator: "x").compactMap {
            Int64($0)
          }
          let area: (partialValue: Int64, overflow: Bool) =
            dimensions.count == 2
            ? dimensions[0].multipliedReportingOverflow(by: dimensions[1]) : (0, false)
          variants.append(
            HLSVariant(
              url: url, bandwidth: bandwidth,
              pixels: area.overflow ? 0 : max(0, area.partialValue), audioGroup: values["AUDIO"]))
          pendingVariant = nil
        } else {
          guard hasDuration, !ended else { throw HLSFailure.invalidPlaylist }
          let previous = segments.last?.resource
          let previousEnd: Int64? =
            previous?.url == url ? previous?.range.map { $0.offset + $0.length } : nil
          let range = try pendingRange.map { try byteRange($0, previousEnd: previousEnd) }
          segments.append(
            HLSSegment(
              resource: HLSResource(url: url, range: range), initialization: initialization,
              duration: segmentDuration))
          pendingRange = nil
          hasDuration = false
        }
      }
    }
    guard pendingVariant == nil, pendingRange == nil, !hasDuration else {
      throw HLSFailure.invalidPlaylist
    }
    if !variants.isEmpty {
      guard segments.isEmpty else { throw HLSFailure.invalidPlaylist }
      return .master(
        variants: variants.sorted {
          if $0.pixels != $1.pixels { return $0.pixels > $1.pixels }
          return $0.bandwidth > $1.bandwidth
        }, audio: audio)
    }
    guard !segments.isEmpty else { throw HLSFailure.invalidPlaylist }
    guard ended else { throw HLSFailure.liveStream }
    return .media(segments)
  }

  private static func resolve(_ value: String, base: URL) throws -> URL {
    guard let url = URL(string: value, relativeTo: base)?.absoluteURL,
      (try? MediaURL.validate(url)) != nil
    else { throw HLSFailure.invalidPlaylist }
    return url
  }
  private static func byteRange(_ text: String, previousEnd: Int64?) throws -> HLSByteRange {
    let parts = text.split(separator: "@", omittingEmptySubsequences: false)
    guard (1...2).contains(parts.count), let length = Int64(parts[0]), length > 0,
      let offset = parts.count == 2 ? Int64(parts[1]) : previousEnd, offset >= 0,
      !offset.addingReportingOverflow(length).overflow
    else { throw HLSFailure.invalidPlaylist }
    return HLSByteRange(offset: offset, length: length)
  }
  private static func attributes(_ line: String) throws -> [String: String] {
    guard let colon = line.firstIndex(of: ":") else { throw HLSFailure.invalidPlaylist }
    var fields: [String] = []
    var current = ""
    var quoted = false
    for character in line[line.index(after: colon)...] {
      if character == "\"" { quoted.toggle() }
      if character == ",", !quoted {
        fields.append(current)
        current = ""
      } else {
        current.append(character)
      }
    }
    guard !quoted else { throw HLSFailure.invalidPlaylist }
    fields.append(current)
    var result: [String: String] = [:]
    for field in fields {
      guard let equals = field.firstIndex(of: "=") else { throw HLSFailure.invalidPlaylist }
      let key = field[..<equals].trimmingCharacters(in: .whitespaces)
      var value = field[field.index(after: equals)...].trimmingCharacters(in: .whitespaces)
      let quoted = value.hasPrefix("\"")
      if quoted {
        guard value.hasSuffix("\""), value.count >= 2 else { throw HLSFailure.invalidPlaylist }
        value = String(value.dropFirst().dropLast())
      }
      // A quoted string may be empty (`NAME=""`); an unquoted value may not.
      guard !key.isEmpty, quoted || !value.isEmpty, result[key] == nil else {
        throw HLSFailure.invalidPlaylist
      }
      result[key] = value
    }
    return result
  }
}
