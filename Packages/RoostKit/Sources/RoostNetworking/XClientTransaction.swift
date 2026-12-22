import CryptoKit
import Foundation

/// Failures from parsing transaction material or generating the header.
public enum XClientTransactionError: Error, Sendable, Equatable {
  case keyTooShort
  case noFrames
  case malformedFrame
  case rowIndexOutOfRange
  case indicesMissing
  case indexOutOfRange
  case headerMalformed
}

/// The four SVG frames of the loading animation, in document order, each parsed into its rows of
/// integers. The frames are stable across page loads; only the verification key changes.
public struct XClientTransactionFrames: Sendable, Equatable {
  /// `frames[i]` is one SVG's second `<path>` `d` split on "C", each segment read as its integers.
  public let frames: [[[Int]]]
  public init(frames: [[[Int]]]) { self.frames = frames }
}

/// The on-demand script's key-byte indices: the first selects the animation row, the rest pick
/// the key bytes multiplied into the frame time.
public struct XClientTransactionIndices: Sendable, Equatable {
  public let all: [Int]
  public init(all: [Int]) { self.all = all }
  var rowIndexKeyByte: Int? { all.first }
  var frameTimeKeyBytes: ArraySlice<Int> { all.dropFirst() }
}

/// One page load's material: the verification key (changes every load) and the animation key
/// derived from the static frames and indices. Built once, reused for every request of that load.
public struct XClientTransactionMaterial: Sendable, Equatable {
  public let key: [UInt8]
  public let animationKey: String
  public init(key: [UInt8], animationKey: String) {
    self.key = key
    self.animationKey = animationKey
  }
}

/// The `x-client-transaction-id` header the web client sends with its API requests. The contract
/// snapshot does not contain this algorithm (plan decision D3): this is an independent Swift
/// implementation. Browser-generated headers were reproduced from the same page load's frames
/// and indices on 2026-09-26 (see the channel probe report). Endpoint enablement remains separate
/// from algorithm validation and still requires successful reads and response fixtures.
public enum XClientTransaction {
  static let keyword = "obfiowerehiring"
  static let trailer: UInt8 = 3
  static let epochMilliseconds = 1_682_924_400_000
  static let totalTime = 4096.0

  // MARK: Header

  /// The animation key for one load's key and the page's frames and indices. Deterministic: it
  /// does not depend on the request, the time, or any random byte.
  public static func animationKey(
    key: [UInt8], frames: XClientTransactionFrames, indices: XClientTransactionIndices
  ) throws -> String {
    guard let rowSource = indices.rowIndexKeyByte else {
      throw XClientTransactionError.indicesMissing
    }
    guard frames.frames.count >= 4, key.count > 5 else { throw XClientTransactionError.keyTooShort }
    func byte(_ index: Int) throws -> Int {
      guard index >= 0, index < key.count else { throw XClientTransactionError.indexOutOfRange }
      return Int(key[index])
    }
    let rowIndex = try byte(rowSource) % 16
    var frameTime = 1
    for index in indices.frameTimeKeyBytes {
      let factor = try byte(index) % 16
      let (product, overflow) = frameTime.multipliedReportingOverflow(by: factor)
      guard !overflow else { throw XClientTransactionError.indicesMissing }
      frameTime = product
    }
    let quantized = jsRound(Double(frameTime) / 10) * 10
    let frame = frames.frames[Int(key[5]) % 4]
    guard rowIndex >= 0, rowIndex < frame.count else {
      throw XClientTransactionError.rowIndexOutOfRange
    }
    let row = frame[rowIndex]
    guard row.count >= 7 else { throw XClientTransactionError.malformedFrame }
    return animate(row: row, target: Double(quantized) / totalTime)
  }

  /// The header value for one request. `timeMilliseconds` and `random` are injected so the same
  /// inputs always give the same header, which the tests and the golden check depend on.
  public static func transactionID(
    method: String, path: String, key: [UInt8], animationKey: String,
    timeMilliseconds: Int, random: UInt8
  ) -> String {
    let seconds = (timeMilliseconds - epochMilliseconds) / 1000
    let timeBytes = (0..<4).map { UInt8((seconds >> ($0 * 8)) & 0xFF) }
    let payload = "\(method)!\(path)!\(seconds)\(keyword)\(animationKey)"
    let digest = SHA256.hash(data: Data(payload.utf8))
    let hash16 = Array(digest.prefix(16))
    let bytes = key + timeBytes + hash16 + [trailer]
    var out = [random]
    out.append(contentsOf: bytes.map { $0 ^ random })
    let encoded = Data(out).base64EncodedString()
    return String(encoded.reversed().drop(while: { $0 == "=" }).reversed())
  }

  /// The fields a header carries once its random byte is removed and the rest is un-XORed: the
  /// key, the four little-endian time bytes, the 16 hash bytes, and the trailer. Used by the tests
  /// and by the golden check that reproduces the hash from Roost's own frames.
  public struct Decoded: Sendable, Equatable {
    public let random: UInt8
    public let key: [UInt8]
    public let timeBytes: [UInt8]
    public let seconds: Int
    public let hash16: [UInt8]
    public let trailer: UInt8
  }

  public static func decode(_ header: String) throws -> Decoded {
    var padded = header
    while padded.count % 4 != 0 { padded.append("=") }
    guard let data = Data(base64Encoded: padded), data.count >= 22 else {
      // 0 key bytes would still leave random + 4 + 16 + 1 = 22 bytes; a real key makes it longer.
      throw XClientTransactionError.headerMalformed
    }
    let random = data[data.startIndex]
    let bytes = data.dropFirst().map { $0 ^ random }
    let keyLength = bytes.count - 21
    guard keyLength >= 1 else { throw XClientTransactionError.headerMalformed }
    let key = Array(bytes[0..<keyLength])
    let timeBytes = Array(bytes[keyLength..<(keyLength + 4)])
    let hash16 = Array(bytes[(keyLength + 4)..<(keyLength + 20)])
    let trailer = bytes[keyLength + 20]
    var seconds = 0
    for (offset, value) in timeBytes.enumerated() { seconds |= Int(value) << (offset * 8) }
    return Decoded(
      random: random, key: key, timeBytes: timeBytes, seconds: seconds, hash16: hash16,
      trailer: trailer)
  }

  // MARK: Golden check

  /// A value-free account of checking Roost's algorithm against a header a browser generated for a
  /// known request during the same page load. Booleans only: no key, hash, or header value is kept,
  /// so a Debug probe can record it. `headerReproduced` is the golden vector — Roost rebuilt the
  /// exact header from its own frames and indices plus the key the header carries.
  public struct GoldenCheck: Sendable, Codable, Equatable {
    public let keyParsed: Bool
    public let framesParsed: Bool
    public let indicesParsed: Bool
    public let materialParsed: Bool
    public let headerDecoded: Bool
    public let keyMatchesPage: Bool
    public let headerReproduced: Bool
    /// The byte count of the key the header carries; nil when it could not be decoded.
    public let keyByteCount: Int?
    public init(
      keyParsed: Bool, framesParsed: Bool, indicesParsed: Bool,
      materialParsed: Bool, headerDecoded: Bool, keyMatchesPage: Bool, headerReproduced: Bool,
      keyByteCount: Int?
    ) {
      self.keyParsed = keyParsed
      self.framesParsed = framesParsed
      self.indicesParsed = indicesParsed
      self.materialParsed = materialParsed
      self.headerDecoded = headerDecoded
      self.keyMatchesPage = keyMatchesPage
      self.headerReproduced = headerReproduced
      self.keyByteCount = keyByteCount
    }
  }

  /// Checks a browser-generated header against Roost's own algorithm for the request it was made
  /// for — `method` and `path` (the request's percent-encoded path). Never throws: every failure
  /// becomes a false, so a Debug probe records the outcome without keeping any value. The golden
  /// vector holds when `headerReproduced` is true: Roost rebuilt the exact header from its own
  /// frames and indices plus the key the header carries.
  public static func goldenCheck(
    header: String, method: String, path: String, homeHTML: String, ondemandScript: String
  ) -> GoldenCheck {
    let pageKey = try? parseKey(homeHTML: homeHTML)
    let frames = try? parseFrames(homeHTML: homeHTML)
    let indices = try? parseIndices(ondemandScript: ondemandScript)
    let materialParsed = pageKey != nil && frames != nil && indices != nil
    guard let decoded = try? decode(header) else {
      return GoldenCheck(
        keyParsed: pageKey != nil, framesParsed: frames != nil, indicesParsed: indices != nil,
        materialParsed: materialParsed, headerDecoded: false, keyMatchesPage: false,
        headerReproduced: false, keyByteCount: nil)
    }
    let keyMatchesPage = pageKey == decoded.key
    var headerReproduced = false
    if let frames, let indices,
      let animation = try? animationKey(key: decoded.key, frames: frames, indices: indices)
    {
      let rebuilt = transactionID(
        method: method, path: path, key: decoded.key, animationKey: animation,
        timeMilliseconds: decoded.seconds * 1000 + epochMilliseconds, random: decoded.random)
      headerReproduced = unpadded(rebuilt) == unpadded(header)
    }
    return GoldenCheck(
      keyParsed: pageKey != nil, framesParsed: frames != nil, indicesParsed: indices != nil,
      materialParsed: materialParsed, headerDecoded: true, keyMatchesPage: keyMatchesPage,
      headerReproduced: headerReproduced, keyByteCount: decoded.key.count)
  }

  private static func unpadded(_ value: String) -> String {
    String(value.reversed().drop(while: { $0 == "=" }).reversed())
  }

  // MARK: Animation

  static func animate(row: [Int], target: Double) -> String {
    let fromColor = row[0..<3].map(Double.init) + [1.0]
    let toColor = row[3..<6].map(Double.init) + [1.0]
    let toRotation = solve(Double(row[6]), min: 60, max: 360, floor: true)
    let rest = Array(row[7...])
    let curves = rest.enumerated().map { index, value in
      solve(Double(value), min: index.isMultiple(of: 2) ? 0 : -1, max: 1, floor: false)
    }
    let value = cubicValue(curves: curves, time: target)
    let color = interpolate(fromColor, toColor, value).map { min(max($0, 0), 255) }
    let rotation = toRotation * value  // interpolate([0], [toRotation]) is a plain scale.
    let matrix = rotationMatrix(degrees: rotation)

    var parts: [String] = color[0..<3].map { String(pyRoundToInt($0), radix: 16) }
    for entry in matrix {
      var rounded = round2(entry)
      if rounded < 0 { rounded = -rounded }
      let hex = floatToHex(rounded)
      if hex.hasPrefix(".") {
        parts.append("0" + hex)
      } else {
        parts.append(hex.isEmpty ? "0" : hex)
      }
    }
    parts.append("0")
    parts.append("0")
    return parts.joined().replacingOccurrences(of: ".", with: "").replacingOccurrences(
      of: "-", with: "")
  }

  static func solve(_ value: Double, min: Double, max: Double, floor: Bool) -> Double {
    let result = value * (max - min) / 255 + min
    return floor ? result.rounded(.down) : round2(result)
  }

  static func interpolate(_ from: [Double], _ to: [Double], _ fraction: Double) -> [Double] {
    zip(from, to).map { $0 * (1 - fraction) + $1 * fraction }
  }

  static func rotationMatrix(degrees: Double) -> [Double] {
    let radians = degrees * .pi / 180
    return [cos(radians), -sin(radians), sin(radians), cos(radians)]
  }

  /// The cubic-bezier easing the animation uses, solved by bisection to the same tolerance as the
  /// web client. `curves` holds the two control points as `[x1, y1, x2, y2]`.
  static func cubicValue(curves: [Double], time: Double) -> Double {
    guard curves.count >= 4 else { return 0 }
    if time <= 0 {
      var start = 0.0
      if curves[0] > 0 {
        start = curves[1] / curves[0]
      } else if curves[1] == 0, curves[2] > 0 {
        start = curves[3] / curves[2]
      }
      return start * time
    }
    if time >= 1 {
      var end = 1.0
      if curves[2] < 1 {
        end = (curves[3] - 1) / (curves[2] - 1)
      } else if curves[2] == 1, curves[0] < 1 {
        end = (curves[1] - 1) / (curves[0] - 1)
      }
      return 1 + end * (time - 1)
    }
    var mid = 0.0
    var start = 0.0
    var end = 1.0
    for _ in 0..<64 where start < end {
      mid = (start + end) / 2
      if mid == start || mid == end { break }
      let estimate = cubicCalculate(curves[0], curves[2], mid)
      if abs(time - estimate) < 0.00001 { return cubicCalculate(curves[1], curves[3], mid) }
      if estimate < time { start = mid } else { end = mid }
    }
    return cubicCalculate(curves[1], curves[3], mid)
  }

  static func cubicCalculate(_ a: Double, _ b: Double, _ m: Double) -> Double {
    3 * a * pow(1 - m, 2) * m + 3 * b * (1 - m) * pow(m, 2) + pow(m, 3)
  }

  /// The web client's own hex of a non-negative fraction: whole part first, then, after a dot, the
  /// hexadecimal fraction digit by digit until the double reaches zero. The caller drops the dot.
  static func floatToHex(_ input: Double) -> String {
    var x = input
    var result = [Character]()
    var quotient = Int(x)
    let fraction = x - Double(quotient)
    while quotient > 0 {
      quotient = Int(x / 16)
      let remainder = Int(x - Double(quotient) * 16)
      result.insert(hexDigit(remainder), at: 0)
      x = Double(quotient)
    }
    if fraction == 0 { return String(result) }
    result.append(".")
    var frac = fraction
    while frac > 0 {
      frac *= 16
      let integer = Int(frac)
      frac -= Double(integer)
      result.append(hexDigit(integer))
    }
    return String(result)
  }

  private static func hexDigit(_ value: Int) -> Character {
    value > 9 ? Character(UnicodeScalar(UInt8(value + 87))) : Character(String(value))
  }

  /// `Math.round`: half rounds toward positive infinity, matching the web client's rounding of the
  /// frame time.
  static func jsRound(_ value: Double) -> Int { Int((value + 0.5).rounded(.down)) }

  /// Round to the nearest integer, halves to even, as the web client's `round` does for colors.
  static func pyRoundToInt(_ value: Double) -> Int { Int(value.rounded(.toNearestOrEven)) }

  /// Round to two decimals, halves to even, as the web client's `round(x, 2)` does.
  static func round2(_ value: Double) -> Double { (value * 100).rounded(.toNearestOrEven) / 100 }

  // MARK: Parsing

  /// The key from the page's `twitter-site-verification` meta, base64-decoded to its bytes.
  public static func parseKey(homeHTML: String) throws -> [UInt8] {
    guard
      let regex = try? Regex(
        #"<meta[^>]*name=["']twitter-site-verification["'][^>]*content=["']([^"']+)["']"#),
      let match = try? regex.firstMatch(in: homeHTML), match.count > 1,
      let range = match[1].range, let data = Data(base64Encoded: String(homeHTML[range]))
    else { throw XClientTransactionError.keyTooShort }
    return Array(data)
  }

  /// The four loading-animation frames, in document order, each parsed from its second `<path>`.
  public static func parseFrames(homeHTML: String) throws -> XClientTransactionFrames {
    guard
      let svgRegex = try? Regex(#"<svg[^>]*id=["']loading-x-anim[^"']*["'][\s\S]*?</svg>"#),
      let pathRegex = try? Regex(#"<path[^>]*\sd=["']([^"']+)["']"#)
    else { throw XClientTransactionError.noFrames }
    var frames: [[[Int]]] = []
    for svg in homeHTML.matches(of: svgRegex) {
      let markup = String(homeHTML[svg.range])
      let paths = markup.matches(of: pathRegex).compactMap {
        $0[1].range.map { String(markup[$0]) }
      }
      guard paths.count >= 2 else { throw XClientTransactionError.malformedFrame }
      frames.append(try parsePath(paths[1]))
    }
    guard frames.count >= 4 else { throw XClientTransactionError.noFrames }
    return XClientTransactionFrames(frames: frames)
  }

  /// One `<path>` `d`: drop the leading move command (the web client drops nine characters), split
  /// on "C", and read each segment as its runs of digits.
  static func parsePath(_ d: String) throws -> [[Int]] {
    guard d.count >= 9 else { throw XClientTransactionError.malformedFrame }
    let body = String(d.dropFirst(9))
    return body.split(separator: "C", omittingEmptySubsequences: false).map { segment in
      segment.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
    }
  }

  /// The key-byte indices from the on-demand or `x-web` transaction script: every `(x[NN], 16)` in
  /// order (also matching `parseInt(x[NN], 16)` and bracketed expressions `x[NN], 16`).
  public static func parseIndices(ondemandScript: String) throws -> XClientTransactionIndices {
    guard let regex = try? Regex(#"\(\s*[A-Za-z_$][\w$]*\[(\d{1,2})\],\s*16\s*\)"#) else {
      throw XClientTransactionError.indicesMissing
    }
    let indices = ondemandScript.matches(of: regex).compactMap {
      $0[1].range.flatMap { Int(ondemandScript[$0]) }
    }
    guard !indices.isEmpty, indices.count <= 16 else {
      throw XClientTransactionError.indicesMissing
    }
    return XClientTransactionIndices(all: indices)
  }

  /// Parses the page and script into material, computing the animation key once.
  public static func material(homeHTML: String, ondemandScript: String) throws
    -> XClientTransactionMaterial
  {
    try material(homeHTML: homeHTML, indices: parseIndices(ondemandScript: ondemandScript))
  }

  /// The same with indices already known for the page's script.
  public static func material(homeHTML: String, indices: XClientTransactionIndices) throws
    -> XClientTransactionMaterial
  {
    let key = try parseKey(homeHTML: homeHTML)
    let frames = try parseFrames(homeHTML: homeHTML)
    let animation = try animationKey(key: key, frames: frames, indices: indices)
    return XClientTransactionMaterial(key: key, animationKey: animation)
  }
}
